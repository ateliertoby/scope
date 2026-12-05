import Foundation
import SQLite3

/// 會話持久化的 SQLite 層。
///
/// 為什麼要自己寫一層薄 wrapper 而不用現成套件：這一層日後要放 history、
/// downloads、診斷聚合 —— 都是「一個 schema、幾個查詢」的形狀。加一個
/// 第三方依賴換來同樣的東西，代價是每次 Swift 版本升級多一個要等的套件。
/// 真正的成本是 `prepare` / `step` / `finalize` 這三句，不是一個框架。
///
/// **執行緒**：這個類別沒有鎖，由單一隊列獨佔使用（`SessionCoordinator`）。
/// 標成 `@unchecked Sendable` 只是為了讓它可以被傳進那個隊列，不是宣稱它
/// 可以並行使用 —— 開啟時加了 `SQLITE_OPEN_FULLMUTEX` 是第二道防線，
/// 不是許可證。
public final class SessionStore: @unchecked Sendable {

    public enum StoreError: Error, CustomStringConvertible {
        case open(code: Int32, message: String)
        case statement(sql: String, code: Int32, message: String)
        /// 資料庫版本比這個 build 新。**拒絕開啟**而不是嘗試讀：
        /// 用舊 schema 的理解去寫新資料，就是把使用者的會話弄壞。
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

    /// 目前的 schema 版本。
    ///
    /// 改 schema 時**只加不減**：加一個 `migrate(from:)` 分支，不要把舊表
    /// 砍掉重建 —— 使用者的分頁清單是資料，不是快取。
    ///
    /// | 版本 | 改動 |
    /// |---|---|
    /// | 1 | `session_tabs(position, url, title, is_active)` ＋ `session_meta` |
    /// | 2 | M3 C6：`session_tabs.scroll_y REAL NOT NULL DEFAULT 0` |
    /// | 3 | M4 M1：`history(url, title, visit_count, last_visited)` |
    public static let schemaVersion = 3

    /// v1 的資料庫在遷移之前會被複製到這裡（不覆寫、不刪除）。
    ///
    /// **為甚麼是 `cp` 而不是計劃寫的 `mv`**：`mv` 之後如果遷移失敗，使用者
    /// 連原本那個資料庫都沒有了 —— 而「開不起來」與「分頁全部消失」是兩個
    /// 嚴重程度差很遠的結果。`cp` 在最壞情況下留下兩個檔案，其中一個仍然
    /// 讀得回全部分頁。
    public var backupURL: URL {
        backupURL(forVersion: 1)
    }

    /// 由 v`version` 遷移之前留下的備份位置（`session.db.v2.bak` …）。
    ///
    /// 每個舊版本各自一份：v1 → v3 的使用者只會有 `.v1.bak`，v2 → v3 的只會有
    /// `.v2.bak`。共用一個檔名的話，「已經有備份就不覆寫」那條規則會令 v2 的
    /// 使用者拿不到任何新備份（舊的 `.v1.bak` 擋住了）。
    public func backupURL(forVersion version: Int) -> URL {
        URL(fileURLWithPath: path + ".v\(version).bak")
    }

    public let path: String
    private var handle: OpaquePointer?

    /// 預設位置：`~/Library/Application Support/Scope/Default/session.db`（SPEC §8.1）。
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

        // 備份要在**開啟之前**做：`migrate()` 會 ALTER TABLE，而 WAL 之下
        // 那個改動可能還在 -wal 檔案裡 —— 遷移之後再 cp 會拿到一個「一半新
        // 一半舊」的副本。這裡是唯一一個「確定還沒有寫入」的時刻。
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

    /// WAL：一次寫入不需要重寫整個檔案，而且 crash 之後由 SQLite 自己回滾
    /// 未提交的交易。會話資料庫正好是「常常寫、每次寫一點」的形狀。
    private func migrate() throws {
        // **先讀版本，之後才動任何東西。** `PRAGMA journal_mode = WAL` 本身
        // 就會改檔案（header 的一個 byte），所以「讀版本」一定要排在它前面
        // —— 否則一個「版本 99，拒絕開啟」的資料庫在我們拒絕之前已經被改過。
        let found = try readSchemaVersion()
        if let found, found > Self.schemaVersion {
            throw StoreError.unsupportedSchema(found: found, expected: Self.schemaVersion)
        }

        try execute("PRAGMA journal_mode = WAL;")
        // 外鍵暫時沒有，但先開著：history 與 downloads 之後會用到，
        // 而「之後才開」意味著已經存在的資料庫要重建一次。
        try execute("PRAGMA foreign_keys = ON;")

        try execute("""
            CREATE TABLE IF NOT EXISTS schema_version (
                version INTEGER NOT NULL
            );
            """)
        // 新庫直接帶 `scroll_y`；v1 的舊庫由下面那條 ALTER 補上。
        // `CREATE TABLE IF NOT EXISTS` 對已存在的表**不會**加欄位，這是
        // 「加了欄位但舊使用者讀不到」的經典來源，所以兩條都要有。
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
            // v1 → v2。`DEFAULT 0` 令舊行自動得到「頂部」，而 `NOT NULL`
            // 令「沒有位置」不會以 NULL 的形式漏進 Swift 那邊。
            try execute("ALTER TABLE session_tabs ADD COLUMN scroll_y REAL NOT NULL DEFAULT 0;")
            NSLog("[scope] 會話資料庫：v1 → v2（加了 scroll_y），舊分頁一律回到頂部")
        }

        // v3：瀏覽歷史。純加表，舊資料不需要搬。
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

    /// 遷移之前把資料庫複製一份。只在「確定是舊版本」時做，而且**不覆寫**
    /// 已經存在的備份 —— 覆寫的話，第二次啟動就會用一個「已經是 v2」的副本
    /// 蓋掉真正的 v1 原檔，那份備份就再也沒有意義了。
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
        // WAL 也一併複製：只複製主檔的話，最近一次寫入（可能在 -wal 裡）
        // 會消失，而那個副本看起來仍然「開得起來、只是少了幾個分頁」。
        for suffix in ["-wal", "-shm"] {
            let source = path + suffix
            guard manager.fileExists(atPath: source) else { continue }
            try? manager.copyItem(at: URL(fileURLWithPath: source),
                                  to: URL(fileURLWithPath: backup.path + suffix))
        }
        NSLog("[scope] 會話資料庫：v%d → v%d，遷移前已備份到 %@",
              version, Self.schemaVersion, backup.lastPathComponent)
    }

    /// 不開啟資料庫（唯讀連線）讀版本。給「要不要備份」與測試用。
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
            // 表不存在（第一次啟動）不是錯誤 —— 回 nil 代表「還沒有版本」。
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// 這一欄在不在。`PRAGMA table_info` 是唯一不靠猜的方法 ——
    /// `CREATE TABLE IF NOT EXISTS` 不會告訴我們它有沒有加欄位。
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
    ///
    /// 回 `nil` 代表「讀不到」；回一個 `tabs` 為空的快照代表「讀得到，但沒有分頁」。
    /// **這兩件事不可以合併**：前者應該保留現有畫面並記錄錯誤，後者應該開
    /// 一個新分頁。混在一起就會出現「資料庫壞了，所以每次啟動都當成第一次」
    /// 這種安靜的資料遺失。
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
                    // 壞掉的一行跳過，不要讓它令整份會話讀不出來。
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
    ///
    /// 這一點是這一節最重要的性質：若「先 DELETE 再逐行 INSERT」而中間失敗，
    /// 使用者的所有分頁會消失，而下一次啟動看起來就像「第一次開這個瀏覽器」——
    /// 沒有任何錯誤訊息，資料卻已經沒了。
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
            // 回滾失敗不可以蓋掉原本的錯誤 —— 原本那個才是原因。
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

    // MARK: - 歷史（v3）

    /// 記一次造訪。**單一 upsert**：不是「先查再決定 INSERT 或 UPDATE」——
    /// 兩句之間若有另一次寫入，就會撞 PRIMARY KEY 或少算一次。
    ///
    /// 空標題不蓋掉舊標題：導航完成時標題常常還沒到（`OnTitleChange` 晚一步），
    /// 若照寫，補全清單會漸漸變成一排只有網址的行。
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

    /// 只更新標題（不算一次造訪）。空標題或沒有那一行時什麼都不做。
    public func updateHistoryTitle(url: String, title: String) throws {
        guard !title.isEmpty else { return }
        try run("UPDATE history SET title = ? WHERE url = ?;") { statement in
            sqlite3_bind_text(statement, 1, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, url, -1, SQLITE_TRANSIENT)
        }
    }

    /// 候補數上限。排序在 Swift 做（`HistoryRanker`），SQL 只負責把範圍縮小。
    static let historyCandidateLimit = 500

    /// 查歷史並排序。
    ///
    /// 有字的時候先用 `LIKE` 篩（url 或 title 含那串字 —— 這是所有匹配等級的
    /// 聯集，所以不會漏掉任何一筆會被 `HistoryRanker` 接受的行），再取最近的
    /// 500 筆交給排序。空字串直接取最近的。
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
            // `%` 與 `_` 是 LIKE 的萬用字元；使用者打的是字面值。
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

    /// prepare → bind → step（期待 DONE）→ finalize。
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

/// SQLite 要求「由 SQLite 自己複製這條字串」。Swift 沒有匯出這個常數，
/// 而它的值是 `-1` 轉成函式指標 —— 直接寫 `-1` 會編不過（型別不同）。
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
