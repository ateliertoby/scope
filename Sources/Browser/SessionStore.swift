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
    public static let schemaVersion = 1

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
        try execute("PRAGMA journal_mode = WAL;")
        // 外鍵暫時沒有，但先開著：history 與 downloads 之後會用到，
        // 而「之後才開」意味著已經存在的資料庫要重建一次。
        try execute("PRAGMA foreign_keys = ON;")

        let hasVersionTable = try tableExists("schema_version")
        if hasVersionTable, let found = try readSchemaVersion(), found > Self.schemaVersion {
            throw StoreError.unsupportedSchema(found: found, expected: Self.schemaVersion)
        }

        try execute("""
            CREATE TABLE IF NOT EXISTS schema_version (
                version INTEGER NOT NULL
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS session_tabs (
                position  INTEGER PRIMARY KEY,
                url       TEXT    NOT NULL,
                title     TEXT    NOT NULL,
                is_active INTEGER NOT NULL
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS session_meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)

        if try readSchemaVersion() == nil {
            try execute("INSERT INTO schema_version (version) VALUES (\(Self.schemaVersion));")
        }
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
        let sql = "SELECT url, title, is_active FROM session_tabs ORDER BY position;"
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
                tabs.append(SessionTab(url: url, title: title, isActive: isActive))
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
            let sql = "INSERT INTO session_tabs (position, url, title, is_active) VALUES (?, ?, ?, ?);"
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

    // MARK: - 底層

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
