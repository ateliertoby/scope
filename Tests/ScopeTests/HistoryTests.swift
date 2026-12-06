import Foundation
import SQLite3
import Testing

import Content
@testable import Browser

// MARK: - shouldRecord

@Suite("歷史：哪些網址要記")
struct HistoryShouldRecordTests {

    @Test("http / https 有 host：記")
    func acceptsWeb() {
        #expect(HistoryRanker.shouldRecord(url: URL(string: "https://github.com/apple")!))
        #expect(HistoryRanker.shouldRecord(url: URL(string: "http://example.com")!))
        #expect(HistoryRanker.shouldRecord(url: URL(string: "HTTPS://Example.com/x")!))
    }

    @Test("about / file / data / javascript / 空 host：不記")
    func rejectsInternal() {
        let rejected = [
            "about:blank",
            "file:///Users/me/index.html",
            "data:text/html,<p>hi</p>",
            "javascript:alert(1)",
            "chrome://version",
            "https:///path-only",
            "http:",
        ]
        for raw in rejected {
            guard let url = URL(string: raw) else { continue }
            #expect(!HistoryRanker.shouldRecord(url: url), "\(raw) 不應該被記錄")
        }
    }
}

// MARK: - rank

@Suite("歷史：排序")
struct HistoryRankerTests {

    private let now: TimeInterval = 1_800_000_000
    private let day: TimeInterval = 86_400

    private func entry(_ url: String, _ title: String = "", visits: Int = 1,
                       daysAgo: Double = 0) -> HistoryEntry {
        HistoryEntry(url: url, title: title, visitCount: visits,
                     lastVisited: now - daysAgo * day)
    }

    @Test("空字串：依最近造訪排序，同時間比次數")
    func emptyQueryIsRecency() {
        let entries = [
            entry("https://old.example", visits: 100, daysAgo: 30),
            entry("https://new.example", daysAgo: 0),
            entry("https://tie-low.example", visits: 1, daysAgo: 2),
            entry("https://tie-high.example", visits: 5, daysAgo: 2),
        ]
        let ranked = HistoryRanker.rank(query: "   ", entries: entries, now: now)
        #expect(ranked.map(\.url) == ["https://new.example", "https://tie-high.example",
                                      "https://tie-low.example", "https://old.example"])
    }

    @Test("host 開頭 > 標題開頭 > 子字串（次數再多也不跨級）")
    func matchQualityOrder() {
        let entries = [
            entry("https://example.com/about-git", "Notes", visits: 500),           // 子字串
            entry("https://docs.example/", "Git Book", visits: 200),               // 標題開頭
            entry("https://www.github.com/apple", "Apple", visits: 1, daysAgo: 60), // host 開頭
        ]
        let ranked = HistoryRanker.rank(query: "git", entries: entries, now: now)
        #expect(ranked.map(\.url) == [
            "https://www.github.com/apple",
            "https://docs.example/",
            "https://example.com/about-git",
        ])
    }

    /// 網址開頭只在使用者連 scheme 一起打的時候才跟 host 開頭分得開。
    @Test("網址開頭 > 標題開頭 > 子字串")
    func urlPrefixBeatsTitle() {
        let entries = [
            entry("https://a.example/http://", "Mirror", visits: 300),  // 子字串
            entry("https://b.example/", "http:// explained", visits: 200), // 標題開頭
            entry("http://c.example/", "C", visits: 1, daysAgo: 60),     // 網址開頭
        ]
        let ranked = HistoryRanker.rank(query: "http://", entries: entries, now: now)
        #expect(ranked.map(\.url) == ["http://c.example/", "https://b.example/",
                                       "https://a.example/http://"])
    }

    @Test("同一級之內：次數多、較近的排前面")
    func frecencyBoost() {
        let entries = [
            entry("https://github.com/rarely", visits: 1, daysAgo: 20),
            entry("https://github.com/often", visits: 50, daysAgo: 20),
            entry("https://github.com/recent", visits: 1, daysAgo: 0),
        ]
        let ranked = HistoryRanker.rank(query: "github", entries: entries, now: now)
        #expect(ranked.first?.url == "https://github.com/often")
        #expect(ranked.last?.url == "https://github.com/rarely")
    }

    @Test("不分大小寫（網址與標題）")
    func caseInsensitive() {
        let entries = [entry("https://GitHub.com/X", "Swift Forums")]
        #expect(HistoryRanker.rank(query: "github", entries: entries, now: now).count == 1)
        #expect(HistoryRanker.rank(query: "SWIFT", entries: entries, now: now).count == 1)
        #expect(HistoryRanker.rank(query: "nothing", entries: entries, now: now).isEmpty)
    }

    @Test("剝掉 https:// 與 www. 之後比 host 開頭")
    func strippedHostPrefix() {
        let entries = [entry("https://www.apple.com/mac", "Mac")]
        #expect(HistoryRanker.matchQuality(needle: "apple.com/m", entry: entries[0]) == .hostPrefix)
        #expect(HistoryRanker.matchQuality(needle: "https://www.app", entry: entries[0]) == .urlPrefix)
    }

    @Test("limit：最多回幾筆；0 回空")
    func limit() {
        let entries = (0..<20).map { entry("https://site\($0).example", daysAgo: Double($0)) }
        #expect(HistoryRanker.rank(query: "", entries: entries, now: now).count == 6)
        #expect(HistoryRanker.rank(query: "site", entries: entries, now: now, limit: 3).count == 3)
        #expect(HistoryRanker.rank(query: "site", entries: entries, now: now, limit: 0).isEmpty)
    }

    @Test("同分：較近的在前，再按網址字母排（結果穩定）")
    func deterministicTieBreak() {
        let entries = [
            entry("https://b.example/x", "Same"),
            entry("https://a.example/x", "Same"),
        ]
        let first = HistoryRanker.rank(query: "same", entries: entries, now: now)
        let second = HistoryRanker.rank(query: "same", entries: entries.reversed(), now: now)
        #expect(first.map(\.url) == ["https://a.example/x", "https://b.example/x"])
        #expect(first == second)
    }
}

// MARK: - SessionStore v3

@Suite("歷史：SessionStore v3")
struct HistoryStoreTests {

    /// v2 的 DDL，逐字照 `schemaVersion == 2` 那時的 `migrate()`。
    private static let v2DDL = """
        CREATE TABLE schema_version (version INTEGER NOT NULL);
        INSERT INTO schema_version (version) VALUES (2);
        CREATE TABLE session_tabs (
            position  INTEGER PRIMARY KEY,
            url       TEXT    NOT NULL,
            title     TEXT    NOT NULL,
            is_active INTEGER NOT NULL,
            scroll_y  REAL    NOT NULL DEFAULT 0
        );
        CREATE TABLE session_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        INSERT INTO session_tabs VALUES (0, 'https://a.example/one', 'One', 0, 120.5);
        INSERT INTO session_tabs VALUES (1, 'https://b.example/two', 'Two', 1, 0);
        """

    private func temporaryPath() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-history-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("session.db").path
    }

    private static func makeV2(at path: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            throw NSError(domain: "sqlite", code: -1)
        }
        defer { sqlite3_close_v2(db) }
        guard sqlite3_exec(db, v2DDL, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: Int(sqlite3_errcode(db)))
        }
    }

    private static func tableExists(_ name: String, at path: String) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return false
        }
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(name)';"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    @Test("v2 → v3：分頁與 scroll_y 原封不動、留 .v2.bak、建出 history 表")
    func migratesV2ToV3() throws {
        let path = temporaryPath()
        try Self.makeV2(at: path)
        #expect(SessionStore.onDiskVersion(path: path) == 2)
        #expect(!Self.tableExists("history", at: path))

        let store = try SessionStore(path: path)
        defer { store.close() }

        #expect(SessionStore.schemaVersion == 3)
        #expect(store.schemaVersionOnDisk() == 3)
        let loaded = try #require(store.load())
        #expect(loaded.tabs.map(\.url.absoluteString) == ["https://a.example/one", "https://b.example/two"])
        #expect(loaded.tabs.map(\.title) == ["One", "Two"])
        #expect(loaded.tabs.map(\.scrollY) == [120.5, 0])
        #expect(loaded.tabs.map(\.isActive) == [false, true])

        let backup = store.backupURL(forVersion: 2)
        #expect(backup.path == path + ".v2.bak")
        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(SessionStore.onDiskVersion(path: backup.path) == 2)
        // v2 的使用者不會得到一份 v1 備份。
        #expect(!FileManager.default.fileExists(atPath: store.backupURL.path))

        #expect(Self.tableExists("history", at: path))
        #expect(try store.searchHistory(query: "").isEmpty)
    }

    @Test("全新的庫：直接是 v3，不留任何備份")
    func freshDatabaseIsV3() throws {
        let path = temporaryPath()
        let store = try SessionStore(path: path)
        defer { store.close() }
        #expect(store.schemaVersionOnDisk() == SessionStore.schemaVersion)
        #expect(!FileManager.default.fileExists(atPath: store.backupURL(forVersion: 2).path))
        #expect(Self.tableExists("history", at: path))
    }

    @Test("recordHistory：同一網址只一行，次數累加、時間更新、標題更新")
    func upsert() throws {
        let store = try SessionStore(path: temporaryPath())
        defer { store.close() }

        try store.recordHistory(url: "https://github.com", title: "GitHub", visitedAt: 100)
        try store.recordHistory(url: "https://github.com", title: "GitHub · Home", visitedAt: 200)

        let all = try store.searchHistory(query: "", now: 300)
        #expect(all.count == 1)
        #expect(all[0] == HistoryEntry(url: "https://github.com", title: "GitHub · Home",
                                       visitCount: 2, lastVisited: 200))
    }

    @Test("空標題不蓋掉舊標題（但次數照算）")
    func emptyTitleKeepsOld() throws {
        let store = try SessionStore(path: temporaryPath())
        defer { store.close() }

        try store.recordHistory(url: "https://swift.org", title: "Swift", visitedAt: 100)
        try store.recordHistory(url: "https://swift.org", title: "", visitedAt: 150)

        let entry = try #require(try store.searchHistory(query: "swift", now: 200).first)
        #expect(entry.title == "Swift")
        #expect(entry.visitCount == 2)
        #expect(entry.lastVisited == 150)
    }

    @Test("updateHistoryTitle：只改標題、不加次數；空標題與不存在的網址都不動")
    func updateTitle() throws {
        let store = try SessionStore(path: temporaryPath())
        defer { store.close() }

        try store.recordHistory(url: "https://example.com", title: "", visitedAt: 100)
        try store.updateHistoryTitle(url: "https://example.com", title: "Example Domain")
        try store.updateHistoryTitle(url: "https://example.com", title: "")
        try store.updateHistoryTitle(url: "https://missing.example", title: "Ghost")

        let all = try store.searchHistory(query: "", now: 200)
        #expect(all == [HistoryEntry(url: "https://example.com", title: "Example Domain",
                                     visitCount: 1, lastVisited: 100)])
    }

    @Test("searchHistory：篩選、排序、limit；LIKE 萬用字元當字面值")
    func search() throws {
        let path = temporaryPath()
        let writer = try SessionStore(path: path)
        try writer.recordHistory(url: "https://github.com/apple/swift", title: "apple/swift", visitedAt: 1000)
        try writer.recordHistory(url: "https://developer.apple.com", title: "Apple Developer", visitedAt: 900)
        try writer.recordHistory(url: "https://news.example/100%_real", title: "News", visitedAt: 800)
        for index in 0..<10 {
            try writer.recordHistory(url: "https://apple-\(index).example", title: "", visitedAt: Double(index))
        }
        writer.close()

        // 另一個連線讀回來：確定真的寫進磁碟。
        let store = try SessionStore(path: path)
        defer { store.close() }

        let github = try store.searchHistory(query: "GIT", now: 2000)
        #expect(github.map(\.url) == ["https://github.com/apple/swift"])

        let apple = try store.searchHistory(query: "apple", limit: 4, now: 2000)
        #expect(apple.count == 4)
        // host 開頭（apple-N.example）勝過標題開頭與子字串。
        #expect(apple.allSatisfy { $0.url.hasPrefix("https://apple-") })

        #expect(try store.searchHistory(query: "%_", now: 2000).map(\.url) == ["https://news.example/100%_real"])
        #expect(try store.searchHistory(query: "_", now: 2000).count == 1)
        #expect(try store.searchHistory(query: "zzz", now: 2000).isEmpty)
        #expect(try store.searchHistory(query: "", now: 2000).count == 6)
    }
}

// MARK: - inlineCompletion

@Suite("歷史：行內補全")
struct InlineCompletionTests {

    private func entry(_ url: String, _ title: String = "") -> HistoryEntry {
        HistoryEntry(url: url, title: title, visitCount: 1, lastVisited: 0)
    }

    private func complete(_ typed: String, _ urls: [String]) -> InlineCompletion? {
        HistoryRanker.inlineCompletion(for: typed, topMatches: urls.map { entry($0) })
    }

    @Test("沒打 / ：只補到 host，目標是 origin（去掉 www.）")
    func hostOnly() {
        let c = complete("goo", ["https://www.google.com/search?q=swift"])
        #expect(c == InlineCompletion(fullText: "google.com", suffix: "gle.com",
                                      targetURL: "https://google.com"))
    }

    @Test("host 帶 port")
    func hostWithPort() {
        let c = complete("loc", ["http://localhost:5273/dashboard"])
        #expect(c == InlineCompletion(fullText: "localhost:5273", suffix: "alhost:5273",
                                      targetURL: "http://localhost:5273"))
    }

    @Test("深層網址打 git 也只補 github.com")
    func deepURLStillHostOnly() {
        let c = complete("git", ["https://github.com/foo/bar/pull/12345"])
        #expect(c?.fullText == "github.com")
        #expect(c?.targetURL == "https://github.com")
    }

    @Test("打了 / ：補完整路徑，目標是原網址")
    func pathCompletion() {
        let c = complete("github.com/ap", ["https://github.com/apple/swift"])
        #expect(c == InlineCompletion(fullText: "github.com/apple/swift", suffix: "ple/swift",
                                      targetURL: "https://github.com/apple/swift"))
    }

    @Test("路徑補全保留網址原本的大小寫")
    func pathKeepsURLCasing() {
        let c = complete("github.com/ap", ["https://github.com/Apple/Swift"])
        #expect(c?.fullText == "github.com/apple/Swift")
        #expect(c?.suffix == "ple/Swift")
    }

    @Test("打了 scheme：補完整網址")
    func schemeCompletion() {
        let c = complete("https://git", ["https://github.com/apple/swift"])
        #expect(c == InlineCompletion(fullText: "https://github.com/apple/swift",
                                      suffix: "hub.com/apple/swift",
                                      targetURL: "https://github.com/apple/swift"))
        // 歷史是 www. 開頭，打的沒有 www. 也要能補。
        let www = complete("https://goo", ["https://www.google.com/"])
        #expect(www?.fullText == "https://google.com/")
        #expect(www?.targetURL == "https://www.google.com/")
    }

    @Test("打了 www. 就照 www. 補")
    func typedWWW() {
        let c = complete("www.goo", ["https://www.google.com/x"])
        #expect(c?.fullText == "www.google.com")
        #expect(c?.targetURL == "https://www.google.com")
    }

    @Test("保留使用者打的大小寫")
    func preservesTypedCasing() {
        let c = complete("Goo", ["https://www.google.com/"])
        #expect(c?.fullText == "Google.com")
        #expect(c?.suffix == "gle.com")
    }

    @Test("空字串、含空白：不補")
    func whitespaceOrEmpty() {
        let urls = ["https://www.google.com/"]
        #expect(complete("", urls) == nil)
        #expect(complete("goo ", urls) == nil)
        #expect(complete(" goo", urls) == nil)
        #expect(complete("goo gle", urls) == nil)
    }

    @Test("只有標題或中段匹配：不補")
    func nonPrefixMatches() {
        let titled = [entry("https://example.com/", "Google Docs")]
        #expect(HistoryRanker.inlineCompletion(for: "goo", topMatches: titled) == nil)
        #expect(complete("oogle", ["https://www.google.com/"]) == nil)
        #expect(complete("hub.com/ap", ["https://github.com/apple/swift"]) == nil)
    }

    @Test("已經打完整個 host：不補（也不跳去別的站）")
    func exactHost() {
        #expect(complete("google.com", ["https://www.google.com/search?q=x"]) == nil)
        #expect(complete("google.com", ["https://google.com/", "https://google.com.tw/"]) == nil)
        #expect(complete("github.com/apple/swift", ["https://github.com/apple/swift"]) == nil)
    }

    @Test("依排序取第一個能補的")
    func firstMatchingEntryWins() {
        let c = complete("g", ["https://example.com/g", "https://gitlab.com/", "https://github.com/"])
        #expect(c?.fullText == "gitlab.com")
    }

    @Test("非 http(s) 或沒有 host 的項目跳過")
    func skipsUnparseable() {
        let c = complete("ex", ["file:///example", "https://example.org/a"])
        #expect(c?.targetURL == "https://example.org")
    }
}
