import Foundation
import SQLite3
import Testing

@testable import Browser

/// M3 C6：會話 schema v1 → v2。
///
/// 這一組刻意**用 SQL 直接造一個 v1 資料庫**，不是用新版本存一份再假裝它是舊的。
/// 那個分別很重要：用新版本造出來的庫會有 `scroll_y`，於是「遷移有沒有加欄位」
/// 這一條永遠會過 —— 即使 `ALTER TABLE` 那一段被刪掉。
/// （D8：「用 C4 留下的真實 v1 庫測，不是自己造一個」。單元測試這一層用 v1 的
/// 原始 DDL 造，回歸那一層用使用者機器上真的由舊版寫出來的庫。）
@Suite("會話 v1→v2 遷移")
struct SessionV2Tests {

    // MARK: - 造一個 v1 資料庫

    /// v1 的 DDL，逐字照 `schemaVersion == 1` 那時的 `migrate()`。
    /// **不要**從現在的程式碼生成：那樣就變成「用現在的實作驗現在的實作」。
    private static let v1DDL = """
        CREATE TABLE schema_version (version INTEGER NOT NULL);
        INSERT INTO schema_version (version) VALUES (1);
        CREATE TABLE session_tabs (
            position  INTEGER PRIMARY KEY,
            url       TEXT    NOT NULL,
            title     TEXT    NOT NULL,
            is_active INTEGER NOT NULL
        );
        CREATE TABLE session_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: Int(sqlite3_errcode(db)),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    /// 造一個 v1 資料庫，寫入 `tabs`（url, title, active）。
    private static func makeV1(at path: String,
                               tabs: [(String, String, Bool)]) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            throw NSError(domain: "sqlite", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "無法建立測試資料庫"])
        }
        defer { sqlite3_close_v2(db) }
        try exec(db, v1DDL)
        for (index, tab) in tabs.enumerated() {
            let insert = "INSERT INTO session_tabs (position, url, title, is_active)"
                + " VALUES (\(index), '\(tab.0)', '\(tab.1)', \(tab.2 ? 1 : 0));"
            try exec(db, insert)
        }
    }

    private func temporaryPath(_ name: String) -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-session-v2-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name).path
    }

    // MARK: - 遷移

    @Test("v1 庫開啟後自動遷移到目前版本，分頁與網址不變、位置預設 0")
    func migratesV1ToV2() throws {
        let path = temporaryPath("session.db")
        try Self.makeV1(at: path, tabs: [
            ("https://a.example/one", "One", false),
            ("https://b.example/two", "Two", true),
            ("https://c.example/three", "Three", false),
        ])

        // 前提：造出來的真的是 v1（否則下面每一條都可能在驗一個 v2 庫）。
        #expect(SessionStore.onDiskVersion(path: path) == 1)

        let store = try SessionStore(path: path)
        defer { store.close() }

        // v1 → 目前版本（一路遷移，不是停在 v2）。
        #expect(store.schemaVersionOnDisk() == SessionStore.schemaVersion)
        // 這一條是「`CREATE TABLE IF NOT EXISTS` 不會加欄位」那個坑的守衛：
        // 少了 ALTER，`load()` 會拿到一個空結果或直接失敗。
        let loaded = try #require(store.load())
        #expect(loaded.tabs.map(\.url.absoluteString)
                == ["https://a.example/one", "https://b.example/two",
                    "https://c.example/three"])
        #expect(loaded.tabs.map(\.title) == ["One", "Two", "Three"])
        #expect(loaded.tabs.map(\.isActive) == [false, true, false])
        #expect(loaded.tabs.map(\.scrollY) == [0, 0, 0])
    }

    @Test("遷移之前留下一份 v1 備份，而且它真的是 v1")
    func keepsV1Backup() throws {
        let path = temporaryPath("session.db")
        try Self.makeV1(at: path, tabs: [("https://a.example", "A", true)])

        let store = try SessionStore(path: path)
        defer { store.close() }

        #expect(FileManager.default.fileExists(atPath: store.backupURL.path))
        #expect(store.backupURL == store.backupURL(forVersion: 1))
        #expect(store.backupURL.path.hasSuffix(".v1.bak"))
        // 備份不只是「有一個檔案」：它仍然讀得回 v1 的分頁。
        #expect(SessionStore.onDiskVersion(path: store.backupURL.path) == 1)
        let backup = try SessionStore(path: store.backupURL.path)
        defer { backup.close() }
        // 開備份會把它也遷移成 v2（它是同一個類別）—— 所以「它是 v1」那條
        // 斷言要在開啟之前做，而分頁清單在遷移之後仍然要在。
        let tabs = try #require(backup.load())
        #expect(tabs.tabs.map(\.url.absoluteString) == ["https://a.example"])
    }

    @Test("已經有備份就不覆寫（第二次開啟不會用 v2 蓋掉 v1 原檔）")
    func doesNotOverwriteBackup() throws {
        let path = temporaryPath("session.db")
        try Self.makeV1(at: path, tabs: [("https://a.example", "A", true)])

        // 先放一個有記號的「舊備份」。
        let marker = "這是原本的備份"
        try marker.write(toFile: path + ".v1.bak", atomically: true, encoding: .utf8)

        let store = try SessionStore(path: path)
        defer { store.close() }

        let content = try String(contentsOfFile: store.backupURL.path, encoding: .utf8)
        #expect(content == marker)
    }

    @Test("版本比 2 新：拒絕開啟，而且不改動那個檔案")
    func refusesFutureSchema() throws {
        let path = temporaryPath("future.db")
        try Self.makeV1(at: path, tabs: [("https://a.example", "A", true)])
        // 假裝它是由未來的版本寫的。
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            Issue.record("無法開啟測試資料庫")
            return
        }
        try Self.exec(db, "UPDATE schema_version SET version = 99;")
        sqlite3_close_v2(db)

        #expect(throws: SessionStore.StoreError.self) {
            _ = try SessionStore(path: path)
        }
        // 拒絕的時候不可以偷偷把版本改成 2（那會令下一次啟動「成功」開啟
        // 一個它其實不理解的資料庫）。
        #expect(SessionStore.onDiskVersion(path: path) == 99)
    }

    // MARK: - 位置的往返

    @Test("寫入位置 → 另一個連線讀回同一個值")
    func roundTripsScroll() throws {
        let path = temporaryPath("session.db")
        let writer = try SessionStore(path: path)
        try writer.save(SessionSnapshot(tabs: [
            SessionTab(url: URL(string: "https://a.example")!, title: "A",
                       isActive: true, scrollY: 4321.5),
        ]))
        writer.close()

        let reader = try SessionStore(path: path)
        defer { reader.close() }
        let loaded = try #require(reader.load())
        #expect(loaded.tabs.count == 1)
        #expect(loaded.tabs[0].scrollY == 4321.5)
    }

    @Test("壞掉的位置（NaN／inf／負數／太大）寫成 0，不是夾住")
    func clampsBrokenScroll() throws {
        let path = temporaryPath("session.db")
        let store = try SessionStore(path: path)
        defer { store.close() }

        let broken: [Double] = [.nan, .infinity, -5, 1e12]
        try store.save(SessionSnapshot(tabs: broken.enumerated().map { index, value in
            SessionTab(url: URL(string: "https://a.example/\(index)")!, title: "T",
                       isActive: index == 0, scrollY: value)
        }))
        let loaded = try #require(store.load())
        #expect(loaded.tabs.map(\.scrollY) == [0, 0, 0, 0])
    }

    @Test("sanitized 保留好值、壞值歸零，而且次序不會因此改變")
    func sanitizedKeepsGoodScroll() {
        let tabs = [
            SessionTab(url: URL(string: "https://a.example")!, title: "A",
                       isActive: false, scrollY: 800),
            SessionTab(url: URL(string: "javascript:alert(1)")!, title: "bad",
                       isActive: false, scrollY: 100),
            SessionTab(url: URL(string: "https://b.example")!, title: "B",
                       isActive: true, scrollY: .nan),
        ]
        let clean = SessionSnapshot.sanitized(tabs)
        #expect(clean.count == 2)
        #expect(clean[0].scrollY == 800)
        #expect(clean[1].scrollY == 0)
        #expect(clean[1].isActive)
    }

    @Test("恢復計劃帶住位置：active 與休眠分頁都拿得到")
    func planCarriesScroll() {
        let snapshot = SessionSnapshot(tabs: [
            SessionTab(url: URL(string: "https://a.example")!, title: "A",
                       isActive: true, scrollY: 250),
            SessionTab(url: URL(string: "https://b.example")!, title: "B",
                       isActive: false, scrollY: 900),
        ])
        let plan = SessionRestore.plan(for: snapshot)
        #expect(plan.count == 2)
        #expect(plan[0].isActive && plan[0].scrollY == 250)
        #expect(plan[1].isHibernated && plan[1].scrollY == 900)
    }
}
