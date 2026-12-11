import Foundation
import SQLite3

/// 會話持久化的 SQLite 層。
/// 沒有鎖，由 `SessionCoordinator` 的單一隊列獨佔使用；`@unchecked Sendable` 不代表可以並行使用。
public final class SessionStore: @unchecked Sendable {

    public enum StoreError: Error, CustomStringConvertible {
        case open(code: Int32, message: String)
        case statement(sql: String, code: Int32, message: String)
        /// 資料庫版本比這個 build 新：**拒絕開啟**，避免用舊 schema 寫壞資料。
        case unsupportedSchema(found: Int, expected: Int)
        case closed

        public var description: String {
            switch self {
            case let .open(code, message):
                return "無法開啟會話資料庫（\(code)）：\(message)"
            case let .statement(sql, code, message):
                return "SQL 失敗（\(code)）：\(message) — \(sql)"
            case let .unsupportedSchema(found, expected):
                return "會話資料庫版本 \(found) 比這個版本支援的 \(expected) 新，拒絕開啟"
            case .closed:
                return "會話資料庫已經關閉"
            }
        }
    }

    /// 改 schema 時**只加不減**：加遷移步驟，不可以砍掉舊表重建。
    ///
    /// - 1：`session_tabs(position, url, title, is_active)` ＋ `session_meta`
    /// - 2：`session_tabs.scroll_y REAL NOT NULL DEFAULT 0`
    /// - 3：`history(url, title, visit_count, last_visited)`
    public static let schemaVersion = 3

    /// v1 資料庫的備份位置。用複製而不是搬移：遷移失敗時原檔仍然在。
    public var backupURL: URL {
        backupURL(forVersion: 1)
    }

    /// 由 v`version` 遷移之前的備份位置。每個舊版本各自一份：已有的備份不會被覆寫。
    public func backupURL(forVersion version: Int) -> URL {
        URL(fileURLWithPath: path + ".v\(version).bak")
    }

    public let path: String
    private var handle: OpaquePointer?

    /// `~/Library/Application Support/Scope/Default/session.db`。
    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appending(path: "Scope/Default/session.db")
    }

    public init(path: String) throws {
        self.path = path
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // 備份要在**開啟之前**做：遷移之後 WAL 可能令副本一半新一半舊。
        try? backUpBeforeMigration()

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &db, flags, nil)
        guard status == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let db { sqlite3_close_v2(db) }
            throw StoreError.open(code: status, message: message)
        }
        handle = db
        sqlite3_busy_timeout(db, 2000)

        do {
            try migrate()
        } catch {
            sqlite3_close_v2(db)
            handle = nil
            throw error
        }
    }

    deinit {
        if let handle {
            sqlite3_close_v2(handle)
        }
    }

    public func close() {
        if let handle {
            sqlite3_close_v2(handle)
        }
        handle = nil
    }

    // MARK: - Schema

    private func migrate() throws {
        // **先讀版本，之後才動任何東西**：設定 WAL 本身就會改檔案，而太新的資料庫要原封不動地拒絕。
        let found = try readSchemaVersion()
        if let found, found > Self.schemaVersion {
            throw StoreError.unsupportedSchema(found: found, expected: Self.schemaVersion)
        }

        try execute("PRAGMA journal_mode = WAL;")
        // 目前沒有外鍵，先開啟以備日後使用。
        try execute("PRAGMA foreign_keys = ON;")

        try execute("""
            CREATE TABLE IF NOT EXISTS schema_version (
                version INTEGER NOT NULL
            );
            """)
        // `CREATE TABLE IF NOT EXISTS` 不會為已存在的表加欄位，舊庫由下面的 ALTER 補上。
        try execute("""
            CREATE TABLE IF NOT EXISTS session_tabs (
                position  INTEGER PRIMARY KEY,
                url       TEXT    NOT NULL,
                title     TEXT    NOT NULL,
                is_active INTEGER NOT NULL,
                scroll_y  REAL    NOT NULL DEFAULT 0
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS session_meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)

        if try !columnExists("scroll_y", in: "session_tabs") {
            // v1 → v2。`DEFAULT 0` 令舊行得到「頂部」。
            try execute("ALTER TABLE session_tabs ADD COLUMN scroll_y REAL NOT NULL DEFAULT 0;")
            NSLog("[scope] 會話資料庫：v1 → v2（加了 scroll_y），舊分頁一律回到頂部")
        }

        // v3：純加表，舊資料不需要搬。
        try execute("""
            CREATE TABLE IF NOT EXISTS history (
                url          TEXT    PRIMARY KEY,
                title        TEXT    NOT NULL,
                visit_count  INTEGER NOT NULL DEFAULT 1,
                last_visited REAL    NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_history_last_visited ON history(last_visited DESC);
            """)

        if let found {
            if found < Self.schemaVersion {
                try execute("UPDATE schema_version SET version = \(Self.schemaVersion);")
            }
        } else {
            try execute("INSERT INTO schema_version (version) VALUES (\(Self.schemaVersion));")
        }
    }

    /// 只在舊版本時備份，而且**不覆寫**已有的備份，免得蓋掉真正的原檔。
    private func backUpBeforeMigration() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: path) else { return }
        guard let version = Self.onDiskVersion(path: path), version < Self.schemaVersion else { return }

        let backup = backupURL(forVersion: version)
        guard !manager.fileExists(atPath: backup.path) else {
            NSLog("[scope] 會話資料庫：v%d → v%d，備份已存在（%@）",
                  version, Self.schemaVersion, backup.lastPathComponent)
            return
        }
        try manager.copyItem(at: URL(fileURLWithPath: path), to: backup)
        // WAL 也要複製，否則會漏掉最近的寫入。
        for suffix in ["-wal", "-shm"] {
            let source = path + suffix
            guard manager.fileExists(atPath: source) else { continue }
            try? manager.copyItem(at: URL(fileURLWithPath: source),
                                  to: URL(fileURLWithPath: backup.path + suffix))
        }
        NSLog("[scope] 會話資料庫：v%d → v%d，遷移前已備份到 %@",
              version, Self.schemaVersion, backup.lastPathComponent)
    }

    /// 以唯讀連線讀版本，不會改動檔案。
    public static func onDiskVersion(path: String) -> Int? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        defer { sqlite3_close_v2(db) }

        var statement: OpaquePointer?
        let sql = "SELECT version FROM schema_version LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    public func schemaVersionOnDisk() -> Int? {
        try? readSchemaVersion()
    }

    private func readSchemaVersion() throws -> Int? {
        guard let handle else { throw StoreError.closed }
        let sql = "SELECT version FROM schema_version LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            // 表不存在（第一次啟動）不是錯誤。
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func columnExists(_ column: String, in table: String) throws -> Bool {
        guard let handle else { throw StoreError.closed }
        let sql = "PRAGMA table_info(\(table));"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let raw = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: raw) == column { return true }
        }
        return false
    }

    private func tableExists(_ name: String) throws -> Bool {
        guard let handle else { throw StoreError.closed }
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, name, -1, SQLITE_TRANSIENT)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    // MARK: - 讀

    /// 讀回上一次的會話。
    /// `nil` = 讀不到；空的 `tabs` = 讀得到但沒有分頁。**兩者不可以合併**，否則壞檔會被當成第一次啟動。
    public func load() -> SessionSnapshot? {
        guard let handle else { return nil }
        var tabs: [SessionTab] = []
        let sql = "SELECT url, title, is_active, scroll_y FROM session_tabs ORDER BY position;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            NSLog("[scope] 讀取會話失敗：%@", "\(lastError(sql))")
            return nil
        }
        defer { sqlite3_finalize(statement) }

        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                guard let raw = sqlite3_column_text(statement, 0),
                      let url = URL(string: String(cString: raw)) else {
                    // 跳過壞掉的一行，不要令整份會話讀不出來。
                    continue
                }
                let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
                let isActive = sqlite3_column_int(statement, 2) != 0
                let scrollY = sqlite3_column_double(statement, 3)
                tabs.append(SessionTab(url: url, title: title, isActive: isActive,
                                       scrollY: SessionSnapshot.sanitizedScroll(scrollY)))
            } else if step == SQLITE_DONE {
                break
            } else {
                NSLog("[scope] 讀取會話失敗：%@", "\(lastError(sql))")
                return nil
            }
        }

        let meta = (try? readMeta()) ?? [:]
        let savedAt = meta["saved_at"].flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        return SessionSnapshot(tabs: tabs,
                               cleanExit: meta["clean_exit"] == "1",
                               savedAt: savedAt)
    }

    private func readMeta() throws -> [String: String] {
        guard let handle else { throw StoreError.closed }
        let sql = "SELECT key, value FROM session_meta;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }
        var result: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let key = sqlite3_column_text(statement, 0),
                  let value = sqlite3_column_text(statement, 1) else { continue }
            result[String(cString: key)] = String(cString: value)
        }
        return result
    }

    // MARK: - 寫

    /// 覆寫整份會話。**在一個交易裡**：要麼全部換新，要麼完全沒動。
    public func save(_ snapshot: SessionSnapshot) throws {
        guard let handle else { throw StoreError.closed }
        try execute("BEGIN IMMEDIATE;")
        do {
            try execute("DELETE FROM session_tabs;")
            let sql = "INSERT INTO session_tabs (position, url, title, is_active, scroll_y)"
                + " VALUES (?, ?, ?, ?, ?);"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw lastError(sql)
            }
            defer { sqlite3_finalize(statement) }

            for (index, tab) in snapshot.tabs.enumerated() {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_int64(statement, 1, Int64(index))
                sqlite3_bind_text(statement, 2, tab.url.absoluteString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 3, tab.title, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(statement, 4, tab.isActive ? 1 : 0)
                sqlite3_bind_double(statement, 5, SessionSnapshot.sanitizedScroll(tab.scrollY))
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw lastError(sql)
                }
            }

            try setMeta("clean_exit", snapshot.cleanExit ? "1" : "0")
            try setMeta("saved_at", String(Int(Date().timeIntervalSince1970)))
            try execute("COMMIT;")
        } catch {
            // 回滾失敗不可以蓋掉原本的錯誤。
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func setMeta(_ key: String, _ value: String) throws {
        guard let handle else { throw StoreError.closed }
        let sql = "INSERT INTO session_meta (key, value) VALUES (?, ?) " +
                  "ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, value, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw lastError(sql)
        }
    }

    // MARK: - 歷史

    /// 記一次造訪（單一 upsert）。空標題不蓋掉舊標題：導航完成時標題常常還沒到。
    public func recordHistory(url: String, title: String,
                              visitedAt: TimeInterval = Date().timeIntervalSince1970) throws {
        let sql = """
            INSERT INTO history (url, title, visit_count, last_visited) VALUES (?, ?, 1, ?)
            ON CONFLICT(url) DO UPDATE SET
                visit_count  = visit_count + 1,
                last_visited = excluded.last_visited,
                title = CASE WHEN excluded.title != '' THEN excluded.title ELSE history.title END;
            """
        try run(sql) { statement in
            sqlite3_bind_text(statement, 1, url, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(statement, 3, visitedAt)
        }
    }

    /// 不算一次造訪。空標題或沒有那一行時什麼都不做。
    public func updateHistoryTitle(url: String, title: String) throws {
        guard !title.isEmpty else { return }
        try run("UPDATE history SET title = ? WHERE url = ?;") { statement in
            sqlite3_bind_text(statement, 1, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, url, -1, SQLITE_TRANSIENT)
        }
    }

    /// SQL 只縮小範圍，排序由 `HistoryRanker` 做。
    static let historyCandidateLimit = 500

    /// 先用 `LIKE` 篩（涵蓋 `HistoryRanker` 的所有匹配等級），再取最近的候補交給排序。空字串直接取最近的。
    public func searchHistory(query: String, limit: Int = 6,
                              now: TimeInterval = Date().timeIntervalSince1970) throws -> [HistoryEntry] {
        guard let handle else { throw StoreError.closed }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sql: String
        if needle.isEmpty {
            sql = "SELECT url, title, visit_count, last_visited FROM history"
                + " ORDER BY last_visited DESC LIMIT \(Self.historyCandidateLimit);"
        } else {
            sql = "SELECT url, title, visit_count, last_visited FROM history"
                + " WHERE url LIKE ?1 ESCAPE '\\' OR title LIKE ?1 ESCAPE '\\'"
                + " ORDER BY last_visited DESC LIMIT \(Self.historyCandidateLimit);"
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }
        if !needle.isEmpty {
            // `%` 與 `_` 是 LIKE 的萬用字元，要跳脫。
            let escaped = needle
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            sqlite3_bind_text(statement, 1, "%\(escaped)%", -1, SQLITE_TRANSIENT)
        }

        var entries: [HistoryEntry] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                guard let rawURL = sqlite3_column_text(statement, 0) else { continue }
                let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
                entries.append(HistoryEntry(url: String(cString: rawURL),
                                            title: title,
                                            visitCount: Int(sqlite3_column_int64(statement, 2)),
                                            lastVisited: sqlite3_column_double(statement, 3)))
            } else if step == SQLITE_DONE {
                break
            } else {
                throw lastError(sql)
            }
        }
        return HistoryRanker.rank(query: needle, entries: entries, now: now, limit: limit)
    }

    // MARK: - 底層

    private func run(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        guard let handle else { throw StoreError.closed }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw lastError(sql)
        }
    }

    private func execute(_ sql: String) throws {
        guard let handle else { throw StoreError.closed }
        var message: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(handle, sql, nil, nil, &message)
        guard status == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(message)
            throw StoreError.statement(sql: sql, code: status, message: text)
        }
        sqlite3_free(message)
    }

    private func lastError(_ sql: String) -> StoreError {
        let code = handle.map { sqlite3_errcode($0) } ?? SQLITE_ERROR
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "handle 已關閉"
        return .statement(sql: sql, code: code, message: message)
    }
}

/// 要求 SQLite 自己複製字串。Swift 沒有匯出這個常數。
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
