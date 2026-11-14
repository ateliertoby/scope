import Foundation
import SQLite3
import Testing

import Content
@testable import Browser

// MARK: - 輔助

private func makeTemporaryDirectory() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "scope-session-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func url(_ string: String) -> URL {
    URL(string: string)!
}

private func tab(_ string: String, title: String = "", active: Bool = false) -> SessionTab {
    SessionTab(url: url(string), title: title, isActive: active)
}

/// 直接改資料庫裡的版本號，用來模擬「用新版本 build 開過這個檔案」。
/// 這不是產品路徑，所以用手寫 SQL 而不是給 `SessionStore` 開一個測試用 API。
private func forceSchemaVersion(_ version: Int, at path: URL) {
    var db: OpaquePointer?
    guard sqlite3_open(path.path, &db) == SQLITE_OK, let db else { return }
    defer { sqlite3_close_v2(db) }
    sqlite3_exec(db, "UPDATE schema_version SET version = \(version);", nil, nil, nil)
}

/// 在 `session_tabs` 上裝一個「遇到 boom 就 abort」的 trigger。
///
/// 為甚麼不用 `chmod` 令目錄唯讀：**已開啟的 file descriptor 不受權限改變
/// 影響**。第一版就是那樣寫的，結果「寫入失敗」那一條根本沒有失敗（測試
/// 自己紅了，但它紅得對 —— 它證明的是「我的破壞沒有落地」）。trigger 在
/// 交易中途 abort，才真的會走到「DELETE 已經執行、INSERT 到一半」那一格，
/// 也就是我們要驗的回滾路徑。
private func installFailingTrigger(at path: URL) {
    var db: OpaquePointer?
    guard sqlite3_open(path.path, &db) == SQLITE_OK, let db else { return }
    defer { sqlite3_close_v2(db) }
    let sql = """
        CREATE TRIGGER fail_on_boom BEFORE INSERT ON session_tabs
        WHEN NEW.url LIKE '%boom%'
        BEGIN SELECT RAISE(ABORT, 'boom'); END;
        """
    sqlite3_exec(db, sql, nil, nil, nil)
}

// MARK: - 快照整理

@Suite("會話快照：信任邊界")
struct SessionSanitizeTests {

    @Test("恢復不回來的網址一律丟掉（不是黑名單，是白名單）")
    func dropsNonRestorableSchemes() {
        let tabs = [
            tab("javascript:alert(1)"),
            tab("data:text/html,hello"),
            tab("blob:https://example.com/abc"),
            tab("https://keep.example", active: true),
            tab("about:blank")
        ]
        let result = SessionSnapshot.sanitized(tabs)
        #expect(result.map(\.url.absoluteString) == ["https://keep.example", "about:blank"])
    }

    @Test("about:blank 留著，其他 about: 丟掉（內部頁面跨版本不保證存在）")
    func aboutOnlyBlank() {
        let result = SessionSnapshot.sanitized([tab("about:config"), tab("about:blank")])
        #expect(result.map(\.url.absoluteString) == ["about:blank"])
    }

    @Test("超過上限就截斷（一個壞掉的資料庫不應該令啟動卡死）")
    func capsCount() {
        let tabs = (0..<250).map { tab("https://example.com/\($0)") }
        #expect(SessionSnapshot.sanitized(tabs).count == SessionSnapshot.maxTabs)
        #expect(SessionSnapshot.sanitized(tabs, limit: 3).count == 3)
    }

    @Test("多個 active：第一個贏（不能有兩個 active tab）")
    func onlyOneActive() {
        let result = SessionSnapshot.sanitized([
            tab("https://a.example"),
            tab("https://b.example", active: true),
            tab("https://c.example", active: true)
        ])
        #expect(result.filter(\.isActive).map(\.url.absoluteString) == ["https://b.example"])
    }

    @Test("沒有 active：第一個接手（否則恢復之後沒有任何分頁載入）")
    func defaultActiveIsFirst() {
        let result = SessionSnapshot.sanitized([
            tab("https://a.example"), tab("https://b.example")
        ])
        #expect(result[0].isActive)
        #expect(!result[1].isActive)
    }

    @Test("active 前面有被丟棄的項目：索引要換算，不是照抄原索引")
    func activeIndexRemappedAfterDropping() {
        // 第一個是 javascript:，會被丟掉 → active 由原索引 1 變成新索引 0。
        let result = SessionSnapshot.sanitized([
            tab("javascript:void(0)"),
            tab("https://b.example", active: true),
            tab("https://c.example")
        ])
        #expect(result.count == 2)
        #expect(result[0].url.absoluteString == "https://b.example")
        #expect(result[0].isActive)
    }

    @Test("active 落在上限之外：退回第一個，而不是留下一個沒有 active 的清單")
    func activeBeyondLimit() {
        var tabs = (0..<10).map { tab("https://example.com/\($0)") }
        tabs[8] = tab("https://example.com/active", active: true)
        let result = SessionSnapshot.sanitized(tabs, limit: 3)
        #expect(result.count == 3)
        #expect(result[0].isActive)
        #expect(result.filter(\.isActive).count == 1)
    }

    @Test("標題截斷到 512 字（一個百萬字標題會令每次重畫都變慢）")
    func truncatesTitle() {
        let long = String(repeating: "字", count: 2000)
        let result = SessionSnapshot.sanitized([tab("https://a.example", title: long)])
        #expect(result[0].title.count == 512)
    }

    @Test("空清單：仍然是空清單（不是一個空 active 項目）")
    func emptyStaysEmpty() {
        #expect(SessionSnapshot.sanitized([]).isEmpty)
        #expect(SessionSnapshot.sanitized([tab("javascript:void(0)")]).isEmpty)
    }
}

// MARK: - 恢復計劃

@Suite("恢復計劃：只有 active 真的載入")
struct SessionRestorePlanTests {

    private func snapshot(activeIndex: Int, count: Int = 5) -> SessionSnapshot {
        SessionSnapshot(tabs: (0..<count).map { index in
            tab("https://example.com/\(index)", title: "T\(index)", active: index == activeIndex)
        })
    }

    @Test("5 個分頁、active 是第 3 個 → 1 個真引擎、4 個休眠，次序不變")
    func oneRealRestHibernated() {
        let plan = SessionRestore.plan(for: snapshot(activeIndex: 2))
        #expect(plan.count == 5)
        #expect(plan.map(\.url.absoluteString) == (0..<5).map { "https://example.com/\($0)" })
        #expect(plan.filter { !$0.isHibernated }.map(\.url.absoluteString) == ["https://example.com/2"])
        #expect(plan[2].isActive)
        #expect(plan.filter(\.isActive).count == 1)
    }

    @Test("空的快照 → 空的計劃（呼叫者會開一個新分頁，不是開一個空白分頁）")
    func emptyPlan() {
        #expect(SessionRestore.plan(for: SessionSnapshot()).isEmpty)
    }

    @Test("計劃會套用同一套整理：壞網址不會變成一個休眠分頁")
    func planSanitizes() {
        let plan = SessionRestore.plan(for: SessionSnapshot(tabs: [
            tab("https://ok.example", active: true),
            tab("javascript:alert(1)")
        ]))
        #expect(plan.map(\.url.absoluteString) == ["https://ok.example"])
    }
}

// MARK: - SQLite

@Suite("會話資料庫")
struct SessionStoreTests {

    @Test("第一次開啟：建立 schema 版本 1，讀回空快照（不是 nil）")
    func freshDatabase() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SessionStore(path: directory.appending(path: "session.db").path)

        #expect(store.schemaVersionOnDisk() == SessionStore.schemaVersion)
        let loaded = try #require(store.load())
        #expect(loaded.tabs.isEmpty)
        #expect(loaded.cleanExit == false)
    }

    @Test("往返：5 個分頁的次序、網址、標題、active 都原樣回來")
    func roundTrip() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db").path
        let store = try SessionStore(path: path)

        let snapshot = SessionSnapshot(tabs: [
            tab("https://a.example/1", title: "第一"),
            tab("https://b.example/2", title: "第二"),
            tab("https://c.example/3", title: "第三", active: true),
            tab("file:///tmp/x.html", title: "本機"),
            tab("about:blank", title: "")
        ])
        try store.save(snapshot)

        // **另一個連線**讀：證明東西真的在磁碟上，不是記憶體裡的殘留。
        let reader = try SessionStore(path: path)
        let loaded = try #require(reader.load())
        #expect(loaded.tabs.map(\.url.absoluteString) == snapshot.tabs.map(\.url.absoluteString))
        #expect(loaded.tabs.map(\.title) == snapshot.tabs.map(\.title))
        #expect(loaded.tabs.map(\.isActive) == [false, false, true, false, false])
    }

    @Test("存兩次是覆蓋，不是累加（否則分頁會越開越多）")
    func secondSaveReplaces() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db").path
        let store = try SessionStore(path: path)

        try store.save(SessionSnapshot(tabs: (0..<5).map { tab("https://a.example/\($0)") }))
        try store.save(SessionSnapshot(tabs: [tab("https://b.example", active: true)]))

        let loaded = try #require(store.load())
        #expect(loaded.tabs.map(\.url.absoluteString) == ["https://b.example"])
    }

    @Test("clean_exit 與保存時間有存下來（crash 判定的唯一依據）")
    func metaFlags() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db").path
        let store = try SessionStore(path: path)

        try store.save(SessionSnapshot(tabs: [tab("https://a.example")], cleanExit: true))
        let loaded = try #require(try SessionStore(path: path).load())
        #expect(loaded.cleanExit)
        let savedAt = try #require(loaded.savedAt)
        #expect(abs(savedAt.timeIntervalSinceNow) < 60)
    }

    @Test("空快照合法：清掉所有分頁，不是「寫入失敗」")
    func emptySnapshotIsAllowed() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db").path
        let store = try SessionStore(path: path)

        try store.save(SessionSnapshot(tabs: [tab("https://a.example")]))
        try store.save(SessionSnapshot(tabs: []))

        let loaded = try #require(try SessionStore(path: path).load())
        #expect(loaded.tabs.isEmpty)
    }

    @Test("不是資料庫的檔案：開啟就失敗，不會靜靜當成空會話")
    func garbageFileFails() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db")
        try Data("這不是 SQLite 檔案的內容，只是一堆中文字。".utf8).write(to: path)

        #expect(throws: (any Error).self) {
            _ = try SessionStore(path: path.path)
        }
    }

    @Test("資料庫版本比這個 build 新：拒絕開啟（用舊理解寫新格式等於弄壞它）")
    func newerSchemaRefused() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db")
        let store = try SessionStore(path: path.path)
        try store.save(SessionSnapshot(tabs: [tab("https://a.example")]))
        store.close()
        forceSchemaVersion(SessionStore.schemaVersion + 1, at: path)

        #expect(throws: (any Error).self) {
            _ = try SessionStore(path: path.path)
        }
    }

    @Test("寫入中途失敗要回滾：舊會話不可以被清掉（先 DELETE 再 INSERT 是最危險的寫法）")
    func failedSaveRollsBack() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.db")
        let store = try SessionStore(path: path.path)

        try store.save(SessionSnapshot(tabs: [
            tab("https://old.example", title: "舊的", active: true),
            tab("https://old.example/2", title: "舊的二")
        ]))

        installFailingTrigger(at: path)

        // 第一行會成功寫入（DELETE 之後），第二行 abort → 整個交易要回滾。
        #expect(throws: (any Error).self) {
            try store.save(SessionSnapshot(tabs: [
                tab("https://new.example", active: true),
                tab("https://boom.example")
            ]))
        }

        let loaded = try #require(store.load())
        #expect(loaded.tabs.map(\.url.absoluteString) == [
            "https://old.example", "https://old.example/2"
        ])
        #expect(loaded.tabs.map(\.title) == ["舊的", "舊的二"])
        #expect(loaded.tabs.filter(\.isActive).count == 1)
    }
}

// MARK: - 分頁換裝

@Suite("分頁換裝")
@MainActor
struct TabSurfaceReplacementTests {

    private func makeStore() -> TabStore {
        TabStore { FakeSurface(frame: .zero) }
    }

    @Test("由計劃建回 5 個分頁：次序與 active 都對，只通知一次")
    func restoreBuildsInOrder() {
        let store = makeStore()
        var notifications = 0
        store.onChange = { notifications += 1 }

        let plan = SessionRestore.plan(for: SessionSnapshot(tabs: (0..<5).map { index in
            tab("https://example.com/\(index)", title: "T\(index)", active: index == 3)
        }))
        let created = store.restore(plan) { _ in FakeSurface(frame: .zero) }

        #expect(store.count == 5)
        #expect(store.tabs.map(\.url.absoluteString) == (0..<5).map { "https://example.com/\($0)" })
        #expect(store.activeID == created[3].id)
        // 5 次變更但只通知一次：中間狀態（第一個分頁暫時是 active）不可以漏出去。
        #expect(notifications == 1)
    }

    @Test("換 surface：新的接上 delegate、舊的被關掉")
    func replaceSwapsAndClosesOld() {
        let store = makeStore()
        store.newTab(url: url("https://a.example"))
        let old = store.tabs[0].surface as! FakeSurface
        let replacement = FakeSurface(frame: .zero)

        let id = store.tabs[0].id
        #expect(store.replaceSurface(of: id, with: replacement))

        #expect(store.tabs[0].surface === replacement)
        #expect(replacement.delegate === store)
        #expect(old.closeCount == 1)
    }

    @Test("換一個已經不存在的分頁：回 false，不假裝成功")
    func replaceMissingTabFails() {
        let store = makeStore()
        #expect(!store.replaceSurface(of: UUID(), with: FakeSurface(frame: .zero)))
    }

    @Test("會話快照：只有 active 那一個 isActive（其餘都是 false）")
    func snapshotMarksSingleActive() {
        let store = makeStore()
        store.newTab(url: url("https://a.example"))
        store.newTab(url: url("https://b.example"))
        store.newTab(url: url("https://c.example"))
        store.activate(at: 1)

        let snapshot = store.sessionSnapshot(cleanExit: false) { _ in nil }
        #expect(snapshot.tabs.count == 3)
        #expect(snapshot.tabs.map(\.isActive) == [false, true, false])
        #expect(snapshot.cleanExit == false)
    }

    @Test("會話快照：位置由呼叫者提供，nil 寫成 0（不是缺欄位）")
    func snapshotCarriesScroll() {
        let store = makeStore()
        let a = store.newTab(url: url("https://a.example"))
        store.newTab(url: url("https://b.example"))

        let known: [UUID: Double] = [a.id: 1234.5]
        let snapshot = store.sessionSnapshot(cleanExit: false) { known[$0.id] }
        #expect(snapshot.tabs[0].scrollY == 1234.5)
        // 第二個分頁「不知道」→ 0（頂部）。資料庫那一欄是 NOT NULL，
        // 而 0 與「一個猜出來的位置」之中，0 是唯一不會誤導人的答案。
        #expect(snapshot.tabs[1].scrollY == 0)
    }
}
