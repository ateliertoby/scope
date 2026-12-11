import Foundation
import Security

// 本機 Agent Bridge 的純邏輯：token、HTTP 解析、安全閘、回應序列化。
// 這一層是信任邊界：決定誰可以讀使用者的頁面。`AgentBridgeServer` 只搬 bytes，不做判斷。

// MARK: - Token

public enum BridgeTokenError: Error, Equatable {
    case randomFailed(Int32)
    case posix(String, Int32)
}

public enum BridgeToken {

    /// 32 bytes 的隨機數 → 64 個小寫十六進位字元。
    public static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw BridgeTokenError.randomFailed(status) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// `SCOPE_BRIDGE_TOKEN_PATH`，否則 `~/.config/scope/bridge-token`。
    public static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let raw = environment["SCOPE_BRIDGE_TOKEN_PATH"], !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/scope/bridge-token")
    }

    /// 父目錄 `0700`，檔案由 `open(..., 0600)` 建立，最後原子 `rename`。
    /// 不可以先寫再 `chmod`：中間有一段時間其他使用者讀得到。
    public static func writeToken(_ token: String, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            _ = chmod(directory.path, 0o700)
        }

        let suffix = (try? generate().prefix(12)).map(String.init) ?? String(getpid())
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(suffix).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_TRUNC | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BridgeTokenError.posix("open", errno) }

        var failure: BridgeTokenError?
        // 明確設定一次，不依賴 umask。
        if fchmod(fd, 0o600) != 0 { failure = .posix("fchmod", errno) }
        if failure == nil {
            let bytes = Array((token + "\n").utf8)
            var written = 0
            while written < bytes.count {
                let n = bytes[written...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = .posix("write", errno)
                    break
                }
                written += n
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = .posix("fsync", errno) }
        close(fd)

        if failure == nil, rename(temp.path, url.path) != 0 { failure = .posix("rename", errno) }
        if let failure {
            unlink(temp.path)
            throw failure
        }
    }

    /// 檔案不在、讀不到或是空的回 nil。
    public static func readToken(at url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// 常數時間比較：執行時間只取決於較長那一邊的長度。
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        let length = max(lhs.count, rhs.count)
        var diff: UInt8 = lhs.count == rhs.count ? 0 : 1
        for index in 0..<length {
            let x = index < lhs.count ? lhs[index] : 0
            let y = index < rhs.count ? rhs[index] : 0
            diff |= x ^ y
        }
        return diff == 0
    }
}

// MARK: - 設定

public struct BridgeConfig: Sendable, Equatable {
    public static let defaultPort: UInt16 = 19222

    public let enabled: Bool
    public let port: UInt16
    public let tokenPath: URL
    /// `enabled == true` 時為 nil。
    public let disabledReason: String?

    /// 診斷模式的環境變數特徵。預設不開 bridge，免得第二個實例覆寫使用者正在用的 token；
    /// 要開就明確設 `SCOPE_BRIDGE_PORT`。
    static let diagnosticMarkers = ["TEST", "DUMP", "PROBE", "SOAK", "QUIT", "SEED",
                                    "EXPORT", "SEND_KEYS", "VISIT_SITES", "SELFTEST",
                                    "SESSION_PATH", "SESSION_OFF", "NO_BROWSER", "DIAGNOSTIC"]

    public static func isDiagnostic(environment: [String: String], arguments: [String]) -> Bool {
        if arguments.contains("--dump-layout") { return true }
        return environment.keys.contains { key in
            key.hasPrefix("SCOPE_") && !key.hasPrefix("SCOPE_BRIDGE_")
                && diagnosticMarkers.contains { key.contains($0) }
        }
    }

    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                               arguments: [String] = CommandLine.arguments) -> BridgeConfig {
        let tokenPath = BridgeToken.defaultPath(environment: environment)
        func disabled(_ reason: String) -> BridgeConfig {
            BridgeConfig(enabled: false, port: 0, tokenPath: tokenPath, disabledReason: reason)
        }

        if environment["SCOPE_BRIDGE_OFF"] != nil {
            return disabled("SCOPE_BRIDGE_OFF")
        }
        if let raw = environment["SCOPE_BRIDGE_PORT"]?.trimmingCharacters(in: .whitespaces) {
            guard let value = UInt16(raw) else { return disabled("SCOPE_BRIDGE_PORT=\(raw) 無效") }
            guard value != 0 else { return disabled("SCOPE_BRIDGE_PORT=0") }
            // 明確指定 port 時，診斷模式也開。
            return BridgeConfig(enabled: true, port: value, tokenPath: tokenPath, disabledReason: nil)
        }
        if isDiagnostic(environment: environment, arguments: arguments) {
            return disabled("診斷模式（要開請設 SCOPE_BRIDGE_PORT）")
        }
        return BridgeConfig(enabled: true, port: defaultPort, tokenPath: tokenPath, disabledReason: nil)
    }
}

// MARK: - 請求

public struct BridgeRequest: Sendable, Equatable {
    public let method: String
    /// 已解碼的路徑（不含 query）。
    public let path: String
    public let queryItems: [String: String]
    /// key 一律小寫。
    public let headers: [String: String]
    /// 只有 `PATCH`／`POST` 會有。
    public let body: Data

    public init(method: String, path: String, queryItems: [String: String] = [:],
                headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
    }
}

public enum BridgeParseResult: Sendable, Equatable {
    /// 還沒收完，繼續讀。
    case incomplete
    case complete(BridgeRequest)
    /// 不合法：回這個回應然後關連線。
    case failure(BridgeHTTPResponse)
}

public enum BridgeHTTPParser {

    /// 整個請求（標頭 + body）的上限。
    public static let maxRequestSize = 16 * 1024

    /// 這些標頭重複出現就拒絕，防止 request smuggling。
    static let singletonHeaders: Set<String> = ["host", "authorization", "origin", "content-length"]

    public static func parse(_ data: Data) -> BridgeParseResult {
        if data.count > maxRequestSize {
            return .failure(.error(status: 413, message: "request too large"))
        }
        let terminator = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: terminator) else {
            return .incomplete
        }
        let head = data[data.startIndex..<end.lowerBound]
        guard let text = String(data: head, encoding: .utf8) else {
            return .failure(.error(status: 400, message: "request is not UTF-8"))
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .failure(.error(status: 400, message: "empty request"))
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && $0.isUppercase }),
              parts[1].hasPrefix("/"),
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else {
            return .failure(.error(status: 400, message: "malformed request line"))
        }
        let method = String(parts[0])
        let target = String(parts[1])

        guard let components = URLComponents(string: "http://127.0.0.1" + target) else {
            return .failure(.error(status: 400, message: "malformed request target"))
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(.error(status: 400, message: "malformed header"))
            }
            let name = line[line.startIndex..<colon].lowercased()
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else {
                return .failure(.error(status: 400, message: "malformed header name"))
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                if singletonHeaders.contains(name) {
                    return .failure(.error(status: 400, message: "duplicate \(name) header"))
                }
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }

        // 一律不收 chunked：body 長度只由 Content-Length 決定，防止 request smuggling。
        if headers["transfer-encoding"] != nil {
            return .failure(.error(status: 400, message: "transfer-encoding is not supported"))
        }
        let body = data[end.upperBound...]
        let path = components.path.isEmpty ? "/" : components.path

        // 只有 PATCH／POST 可以帶 body，其他方法拒絕 trailing bytes 與非零 Content-Length。
        // 方法本身合不合法由安全閘決定：token 驗過之前不透露哪些方法存在。
        guard method == "PATCH" || method == "POST" else {
            if !body.isEmpty {
                return .failure(.error(status: 400, message: "unexpected request body"))
            }
            if let rawLength = headers["content-length"] {
                guard let length = Int(rawLength), length == 0 else {
                    return .failure(.error(status: 400, message: "request body is not supported"))
                }
            }
            return .complete(BridgeRequest(method: method, path: path, queryItems: query,
                                           headers: headers))
        }

        // POST 沒有 body 時可以不送 Content-Length；沒有長度卻有 bytes 一律拒絕。
        if method == "POST", headers["content-length"] == nil {
            guard body.isEmpty else {
                return .failure(.error(status: 400, message: "content-length is required"))
            }
            return .complete(BridgeRequest(method: method, path: path, queryItems: query,
                                           headers: headers))
        }

        // Content-Length 必須是純數字（`Int("+5")` 也會過，所以逐字檢查）。
        let headerBytes = end.upperBound - data.startIndex
        guard let rawLength = headers["content-length"],
              !rawLength.isEmpty, rawLength.count <= 6,
              rawLength.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
              let length = Int(rawLength)
        else {
            return .failure(.error(status: 400, message: "content-length is required"))
        }
        guard length <= maxRequestSize - headerBytes else {
            return .failure(.error(status: 413, message: "request too large"))
        }
        if body.count < length { return .incomplete }
        if body.count > length {
            return .failure(.error(status: 400, message: "unexpected bytes after request body"))
        }
        return .complete(BridgeRequest(method: method, path: path, queryItems: query,
                                       headers: headers, body: Data(body)))
    }
}

// MARK: - 安全閘

public enum BridgeSecurity {

    /// `nil` = 放行。次序：Origin → Host → token → 方法；沒有 token 的人不該知道哪些方法存在。
    public static func validate(request: BridgeRequest,
                                expectedToken: String,
                                port: UInt16) -> BridgeHTTPResponse? {
        // 1. 有 Origin（即使空字串）= 網頁或異常客戶端，一律拒絕。
        if request.headers["origin"] != nil {
            return .error(status: 403, message: "cross-origin requests are not allowed")
        }

        // 2. Host 必須是我們自己，防止 DNS rebinding。
        guard let host = request.headers["host"], isAllowedHost(host, port: port) else {
            return .error(status: 403, message: "invalid host")
        }

        // 3. Bearer token。
        guard let authorization = request.headers["authorization"],
              let token = bearerToken(authorization),
              !expectedToken.isEmpty,
              BridgeToken.constantTimeEquals(token, expectedToken)
        else {
            return .error(status: 401, message: "unauthorized")
        }

        // 4. 逐路由的方法白名單。GET 到處都可以（未知路徑由路由層回 404），寫操作只有明確列出的幾條。
        let route = BridgeRoute(method: request.method, path: request.path)
        let allowed: Bool
        switch (request.method, route) {
        case ("GET", _): allowed = true
        case ("PATCH", .patchPin): allowed = true
        case ("POST", .createTab), ("POST", .releaseTab), ("POST", .actTab),
             ("POST", .viewportTab), ("POST", .dockWindow), ("POST", .relaunchApp): allowed = true
        case ("DELETE", .deleteTab): allowed = true
        default: allowed = false
        }
        return allowed
            ? nil
            : .error(status: 405, message: "method not allowed",
                     allow: BridgeRoute.allowedMethods(for: request.path))
    }

    public static func isAllowedHost(_ raw: String, port: UInt16) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        return ["127.0.0.1:\(port)", "localhost:\(port)", "127.0.0.1", "localhost"].contains(host)
    }

    /// scheme 不分大小寫，token 原樣。
    static func bearerToken(_ header: String) -> String? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 7, trimmed.prefix(7).lowercased() == "bearer " else { return nil }
        let token = trimmed.dropFirst(7).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }
}

// MARK: - 回應

public struct BridgeHTTPResponse: Sendable, Equatable {
    public let status: Int
    public let contentType: String
    public let body: Data
    public let allow: String?

    public init(status: Int, contentType: String, body: Data, allow: String? = nil) {
        self.status = status
        self.contentType = contentType
        self.body = body
        self.allow = allow
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    public static func json<T: Encodable>(status: Int = 200, body: T) -> BridgeHTTPResponse {
        do {
            let data = try encoder.encode(body)
            return BridgeHTTPResponse(status: status, contentType: "application/json; charset=utf-8",
                                      body: data)
        } catch {
            return .error(status: 500, message: "encoding failed")
        }
    }

    public static func png(data: Data) -> BridgeHTTPResponse {
        BridgeHTTPResponse(status: 200, contentType: "image/png", body: data)
    }

    public static func error(status: Int, message: String, allow: String? = nil) -> BridgeHTTPResponse {
        struct Payload: Encodable {
            let ok: Bool
            let error: String
            let status: Int
        }
        let data = (try? encoder.encode(Payload(ok: false, error: message, status: status))) ?? Data()
        return BridgeHTTPResponse(status: status, contentType: "application/json; charset=utf-8",
                                  body: data, allow: allow)
    }

    public static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 422: return "Unprocessable Entity"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    /// **刻意沒有** `Access-Control-Allow-*`：網頁不應該讀得到這些回應。
    public func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        if status == 401 {
            head += "WWW-Authenticate: Bearer\r\n"
        }
        if status == 405 {
            head += "Allow: \(allow ?? "GET")\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }
}

// MARK: - 路由與資料形狀

public enum BridgeRoute: Sendable, Equatable {
    case health, tabs, active, activeErrors, activeScreenshot
    /// `GET /pins?status=open|done|wontfix&url=...`
    case pins
    /// `GET /pins/:id/shot`
    case pinShot(String)
    /// `PATCH /pins/:id`，body `{"status": ..., "note": ...}`
    case patchPin(String)
    /// `POST /tabs`，body `{"url": ..., "background": ...}`（皆可省）
    case createTab
    /// `GET /tabs/:id`（與 `/active` 同形狀）
    case tabContext(UUID)
    /// `GET /tabs/:id/errors`
    case tabErrors(UUID)
    /// `GET /tabs/:id/screenshot`（只有 active 分頁截得到，否則 409）
    case tabScreenshot(UUID)
    /// `DELETE /tabs/:id`（只限 Agent 開的、而且仍由 Agent 駕駛的分頁）
    case deleteTab(UUID)
    /// `POST /tabs/:id/release`（Agent 交還控制權）
    case releaseTab(UUID)
    /// `GET /tabs/:id/snapshot`
    case tabSnapshot(UUID)
    /// `POST /tabs/:id/act`
    case actTab(UUID)
    /// `POST /tabs/:id/viewport`
    case viewportTab(UUID)
    /// `POST /window/dock`
    case dockWindow
    /// `POST /app/relaunch`（重啟到磁碟上的最新 build，並恢復所有視窗）
    case relaunchApp
    /// `GET /active/console`、`GET /tabs/:id/console`（`?level=error|warn|all&limit=N`）
    case activeConsole
    case tabConsole(UUID)
    /// `GET /active/network`、`GET /tabs/:id/network`（`?failed=1&filter=<substr>&limit=N`）
    case activeNetwork
    case tabNetwork(UUID)
    /// `GET /tabs/:id/network/:reqId/body`（reqId 是 `r1` 這種短 ID）
    case tabNetworkBody(UUID, String)
    /// `GET /active/inspect`、`GET /tabs/:id/inspect`（`?ref=@e3` 或 `?selector=.card`）
    case activeInspect
    case tabInspect(UUID)
    /// `GET /active/audit`、`GET /tabs/:id/audit`
    case activeAudit
    case tabAudit(UUID)
    /// `GET /active/storage`、`GET /tabs/:id/storage`
    case activeStorage
    case tabStorage(UUID)
    case notFound

    public var tabID: UUID? {
        switch self {
        case .tabContext(let id), .tabErrors(let id), .tabScreenshot(let id), .deleteTab(let id),
             .releaseTab(let id), .tabSnapshot(let id), .actTab(let id), .viewportTab(let id),
             .tabConsole(let id), .tabNetwork(let id), .tabNetworkBody(let id, _),
             .tabInspect(let id), .tabAudit(let id), .tabStorage(let id):
            return id
        default:
            return nil
        }
    }

    public init(path: String) {
        self.init(method: "GET", path: path)
    }

    /// pin ID（之後會組成檔案路徑）與分頁 UUID 都在這裡嚴格驗證，不合法的直接 `.notFound`。
    public init(method: String, path: String) {
        var normalized = path
        while normalized.count > 1, normalized.hasSuffix("/") { normalized.removeLast() }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        let parts = Array(segments)
        /// `/tabs/<uuid>[/suffix]` → uuid；其他一律 nil。
        func tabID(count: Int, suffix: String? = nil) -> UUID? {
            guard parts.count == count, parts[0] == "tabs" else { return nil }
            if let suffix, parts[count - 1] != suffix { return nil }
            return UUID(uuidString: String(parts[1]))
        }

        switch method {
        case "PATCH":
            if parts.count == 2, parts[0] == "pins", PinStore.isValidID(String(parts[1])) {
                self = .patchPin(String(parts[1]))
            } else {
                self = .notFound
            }
            return
        case "POST":
            if normalized == "/tabs" {
                self = .createTab
            } else if let id = tabID(count: 3, suffix: "release") {
                self = .releaseTab(id)
            } else if let id = tabID(count: 3, suffix: "act") {
                self = .actTab(id)
            } else if let id = tabID(count: 3, suffix: "viewport") {
                self = .viewportTab(id)
            } else if normalized == "/window/dock" {
                self = .dockWindow
            } else if normalized == "/app/relaunch" {
                self = .relaunchApp
            } else {
                self = .notFound
            }
            return
        case "DELETE":
            self = tabID(count: 2).map { .deleteTab($0) } ?? .notFound
            return
        default:
            break
        }
        switch normalized {
        case "/health": self = .health
        case "/tabs": self = .tabs
        case "/active": self = .active
        case "/active/errors": self = .activeErrors
        case "/active/screenshot": self = .activeScreenshot
        case "/active/console": self = .activeConsole
        case "/active/network": self = .activeNetwork
        case "/active/inspect": self = .activeInspect
        case "/active/audit": self = .activeAudit
        case "/active/storage": self = .activeStorage
        case "/pins": self = .pins
        default:
            if parts.count == 3, parts[0] == "pins", parts[2] == "shot", PinStore.isValidID(String(parts[1])) {
                self = .pinShot(String(parts[1]))
            } else if let id = tabID(count: 2) {
                self = .tabContext(id)
            } else if let id = tabID(count: 3, suffix: "errors") {
                self = .tabErrors(id)
            } else if let id = tabID(count: 3, suffix: "screenshot") {
                self = .tabScreenshot(id)
            } else if let id = tabID(count: 3, suffix: "snapshot") {
                self = .tabSnapshot(id)
            } else if let id = tabID(count: 3, suffix: "console") {
                self = .tabConsole(id)
            } else if let id = tabID(count: 3, suffix: "network") {
                self = .tabNetwork(id)
            } else if let id = tabID(count: 5, suffix: "body"), parts[2] == "network",
                      DevToolsNetworkEntry.isValidID(String(parts[3])) {
                self = .tabNetworkBody(id, String(parts[3]))
            } else if let id = tabID(count: 3, suffix: "inspect") {
                self = .tabInspect(id)
            } else if let id = tabID(count: 3, suffix: "audit") {
                self = .tabAudit(id)
            } else if let id = tabID(count: 3, suffix: "storage") {
                self = .tabStorage(id)
            } else {
                self = .notFound
            }
        }
    }

    /// 這個路徑支援的 HTTP 方法（給 `405` 的 `Allow` 標頭用）。
    public static func allowedMethods(for path: String) -> String {
        var methods: [String] = []
        for method in ["GET", "POST", "PATCH", "DELETE"] {
            if BridgeRoute(method: method, path: path) != .notFound {
                methods.append(method)
            }
        }
        return methods.isEmpty ? "GET" : methods.joined(separator: ", ")
    }
}

/// `PATCH /pins/:id` 的 body。兩個欄位至少要有一個。
public struct BridgePinPatch: Sendable, Equatable {
    public let status: PinStatus?
    public let note: String?

    public enum ParseError: Error, Equatable {
        case malformed(String)
    }

    public static func parse(_ body: Data) throws -> BridgePinPatch {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw ParseError.malformed("body must be a JSON object")
        }
        var status: PinStatus?
        if let raw = object["status"], !(raw is NSNull) {
            guard let string = raw as? String, let value = PinStatus(rawValue: string) else {
                throw ParseError.malformed("status must be open, done or wontfix")
            }
            status = value
        }
        var note: String?
        if let raw = object["note"], !(raw is NSNull) {
            guard let string = raw as? String else { throw ParseError.malformed("note must be a string") }
            note = string
        }
        guard status != nil || note != nil else {
            throw ParseError.malformed("nothing to update (expected status and/or note)")
        }
        return BridgePinPatch(status: status, note: note)
    }
}

/// `POST /tabs` 的 body，可以整個省略。
///
/// - `url`：只收 `http`／`https` 與 `about:blank`：Agent 不可以讀本機檔案或執行任意腳本。
/// - `background`：預設 `true`，不搶人類的前景分頁。
/// - `control`：`"autopilot"`（預設）或 `"fsd"`。
public struct BridgeCreateTabRequest: Sendable, Equatable {
    public static let blank = URL(string: "about:blank")!

    public let url: URL
    public let background: Bool
    /// 機型名／`WxH`／`desktop`。`nil` = 不指定。
    public let viewport: String?
    public let landscape: Bool
    public let control: TabControl

    public init(url: URL = BridgeCreateTabRequest.blank, background: Bool = true,
                viewport: String? = nil, landscape: Bool = false, control: TabControl = .autopilot) {
        self.url = url
        self.background = background
        self.viewport = viewport
        self.landscape = landscape
        self.control = control
    }

    /// `parse` 已經驗過，所以 `viewport != nil` 時一定有值。
    public var profile: ViewportProfile? {
        viewport.flatMap { ViewportProfile.parse($0, landscape: landscape) }
    }

    public enum ParseError: Error, Equatable {
        case malformed(String)
    }

    public static func parse(_ body: Data) throws -> BridgeCreateTabRequest {
        if body.isEmpty { return BridgeCreateTabRequest() }
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw ParseError.malformed("body must be a JSON object")
        }
        var url = blank
        if let raw = object["url"] {
            guard let string = raw as? String else { throw ParseError.malformed("url must be a string") }
            guard let value = allowedURL(string) else {
                throw ParseError.malformed("url must be http(s) with a host, or about:blank")
            }
            url = value
        }
        var background = true
        if let raw = object["background"] {
            // `JSONSerialization` 的 bool 與數字都是 `NSNumber`；`1`／`0` 不可以當成 bool。
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw ParseError.malformed("background must be a boolean")
            }
            background = number.boolValue
        }
        do {
            let fields = BridgeBodyFields(object)
            return BridgeCreateTabRequest(url: url, background: background,
                                          viewport: try fields.viewport("viewport"),
                                          landscape: try fields.bool("landscape"),
                                          control: try fields.agentControl("control"))
        } catch BridgeBodyError.malformed(let message) {
            throw ParseError.malformed(message)
        }
    }

    /// scheme 白名單（不分大小寫）。回 nil = 拒絕。
    /// 先拒絕空白／控制字元：`URL(string:)` 會自動編碼空白，令 `" javascript:..."` 之類解析成功。
    public static func allowedURL(_ raw: String) -> URL? {
        guard !raw.isEmpty,
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              }),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased()
        else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = url.host(), !host.isEmpty else { return nil }
            return url
        case "about":
            // 只收剛好 `about:blank`，不收 `about:blank#x`、`about:config`。
            let rest = raw.dropFirst(scheme.count + 1)
            return rest == "blank" ? blank : nil
        default:
            return nil
        }
    }
}

// MARK: - 視口與停靠

public enum BridgeBodyError: Error, Equatable {
    case malformed(String)
}

/// JSON body 的嚴格取值：欄位可省，但型別不對或明確 `null` 一律拒絕。別名以第一個出現的為準。
struct BridgeBodyFields {
    private let object: [String: Any]

    init(_ object: [String: Any]) { self.object = object }

    /// 空 body = `{}`。
    init(data: Data) throws {
        if data.isEmpty {
            object = [:]
        } else if let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            object = value
        } else {
            throw BridgeBodyError.malformed("body must be a JSON object")
        }
    }

    private func value(_ names: [String]) throws -> (name: String, raw: Any)? {
        // 每個別名都要驗 null。
        for name in names where object[name] is NSNull {
            throw BridgeBodyError.malformed("\(name) must not be null")
        }
        return names.lazy.compactMap { name in object[name].map { (name, $0) } }.first
    }

    func string(_ names: String...) throws -> String? { try string(names) }

    private func string(_ names: [String]) throws -> String? {
        guard let (name, raw) = try value(names) else { return nil }
        guard let string = raw as? String else { throw BridgeBodyError.malformed("\(name) must be a string") }
        return string
    }

    /// `1`／`0` 不算 bool。
    func bool(_ names: String..., default fallback: Bool = false) throws -> Bool {
        guard let (name, raw) = try value(names) else { return fallback }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw BridgeBodyError.malformed("\(name) must be a boolean")
        }
        return number.boolValue
    }

    func int(_ names: String..., range: ClosedRange<Int>) throws -> Int? {
        guard let (name, raw) = try value(names) else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let int = Int(exactly: number.doubleValue)
        else { throw BridgeBodyError.malformed("\(name) must be an integer") }
        guard range.contains(int) else {
            throw BridgeBodyError.malformed("\(name) must be within \(range.lowerBound)...\(range.upperBound)")
        }
        return int
    }

    func nonNegativeNumber(_ names: String...) throws -> Double? {
        guard let (name, raw) = try value(names) else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0
        else { throw BridgeBodyError.malformed("\(name) must be a non-negative number") }
        return number.doubleValue
    }

    func rejectUnknown(allowed: Set<String>) throws {
        if let name = object.keys.filter({ !allowed.contains($0) }).min() {
            throw BridgeBodyError.malformed("unknown field \(name)")
        }
    }

    /// 只收 `ViewportProfile.parse` 認得的字串，原樣返回。
    func viewport(_ names: String...) throws -> String? {
        guard let string = try string(names) else { return nil }
        guard ViewportProfile.parse(string) != nil else {
            let range = ViewportProfile.dimensionRange
            throw BridgeBodyError.malformed(
                "viewport must be desktop, mobile, iphone, iphone-se, pixel, ipad or WxH "
                    + "(\(range.lowerBound)...\(range.upperBound))")
        }
        return string
    }

    /// 預設 `.autopilot`；不收 `manual`。
    func agentControl(_ names: String...) throws -> TabControl {
        guard let string = try string(names) else { return .autopilot }
        guard let control = TabControl(rawValue: string), control.isAgentControlled else {
            throw BridgeBodyError.malformed("control must be autopilot or fsd")
        }
        return control
    }
}

public struct BridgeViewportRequest: Sendable, Equatable {
    public let profile: ViewportProfile
    public let resizeWindow: Bool

    public static func parse(_ body: Data) throws -> BridgeViewportRequest {
        let fields = try BridgeBodyFields(data: body)
        guard let viewport = try fields.viewport("viewport", "preset"),
              let profile = ViewportProfile.parse(viewport, landscape: try fields.bool("landscape"))
        else { throw BridgeBodyError.malformed("viewport is required") }
        return BridgeViewportRequest(
            profile: profile,
            resizeWindow: try fields.bool("resize_window", "resizeWindow", default: true))
    }
}

/// 寬高是旋轉後的；桌面是 0。
public struct BridgeViewportResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let tabID: String
    public let viewport: String
    public let preset: String
    public let width: Int
    public let height: Int
    public let mobile: Bool
    public let landscape: Bool

    enum CodingKeys: String, CodingKey {
        case ok, viewport, preset, width, height, mobile, landscape
        case tabID = "tab_id"
    }

    public init(tabID: UUID, profile: ViewportProfile) {
        self.ok = true
        self.tabID = tabID.uuidString
        self.viewport = profile.label
        self.preset = profile.preset.rawValue
        self.width = profile.effectiveWidth
        self.height = profile.effectiveHeight
        self.mobile = profile.isMobile
        self.landscape = profile.isLandscape
    }
}

/// `POST /window/dock` 的 body，可以整個省略。
public struct BridgeWindowDockRequest: Sendable, Equatable {
    public static let widthRange = 360...2560

    public let anchorPID: Int?
    /// 錨點 app 的 bundle id，給查不到 PID 的沙箱 shell 用。
    public let anchorBundleID: String?
    public let side: DockSide
    public let width: Int?
    public let viewport: String?
    public let landscape: Bool
    public let newWindow: Bool
    public let activate: Bool
    /// 停靠後開一個前景 Agent 分頁。只收 http(s)。
    public let url: URL?
    /// 沒有 `url` 時沒有作用。
    public var control: TabControl = .autopilot

    /// `parse` 已經驗過，所以 `viewport != nil` 時一定有值。
    public var profile: ViewportProfile? {
        viewport.flatMap { ViewportProfile.parse($0, landscape: landscape) }
    }

    public static func parse(_ body: Data) throws -> BridgeWindowDockRequest {
        let fields = try BridgeBodyFields(data: body)
        var side = DockSide.auto
        if let raw = try fields.string("side") {
            guard let value = DockSide(rawValue: raw) else {
                throw BridgeBodyError.malformed("side must be auto, right or left")
            }
            side = value
        }
        var url: URL?
        if let raw = try fields.string("url") {
            guard let value = BridgeCreateTabRequest.allowedURL(raw), value.scheme?.lowercased() != "about" else {
                throw BridgeBodyError.malformed("url must be http(s) with a host")
            }
            url = value
        }
        return BridgeWindowDockRequest(
            // 上限是 `pid_t`（Int32）：之後會直接轉型。
            anchorPID: try fields.int("anchor_pid", "anchorPID", range: 0...Int(Int32.max)),
            anchorBundleID: try fields.string("anchor_bundle_id", "anchorBundleID"),
            side: side,
            width: try fields.int("width", range: widthRange),
            viewport: try fields.viewport("viewport"),
            landscape: try fields.bool("landscape"),
            newWindow: try fields.bool("new_window", "newWindow"),
            activate: try fields.bool("activate"),
            url: url,
            control: try fields.agentControl("control"))
    }
}

/// `frame` 是 AppKit 座標（左下原點）。
public struct BridgeWindowDockResult: Codable, Sendable, Equatable {
    public struct Frame: Codable, Sendable, Equatable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
    }

    public let ok: Bool
    public let side: DockSide
    public let overlapped: Bool
    public let newWindow: Bool
    public let frame: Frame
    public let tabID: String?

    enum CodingKeys: String, CodingKey {
        case ok, side, overlapped, frame
        case newWindow = "new_window"
        case tabID = "tab_id"
    }

    public init(placement: DockPlacement, newWindow: Bool, tabID: String?) {
        self.ok = true
        self.side = placement.side
        self.overlapped = placement.overlapped
        self.newWindow = newWindow
        self.frame = Frame(x: placement.frame.minX, y: placement.frame.minY,
                           width: placement.frame.width, height: placement.frame.height)
        self.tabID = tabID
    }
}

// MARK: - 自我重啟

public struct BridgeActionError: Error, Sendable, Equatable {
    public let status: Int
    public let message: String

    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }
}

/// `POST /app/relaunch` 的 body，可以整個省略。不認得的欄位一律拒絕，避免筆誤被忽略。
public struct BridgeRelaunchRequest: Sendable, Equatable {
    public static let idleSecondsRange = 0.0...300.0

    public let force: Bool
    public let idleSeconds: Double
    public let activate: Bool

    public init(force: Bool = false, idleSeconds: Double = RelaunchGuard.defaultIdleThreshold,
                activate: Bool = false) {
        self.force = force
        self.idleSeconds = idleSeconds
        self.activate = activate
    }

    public static func parse(_ body: Data) throws -> BridgeRelaunchRequest {
        let fields = try BridgeBodyFields(data: body)
        try fields.rejectUnknown(allowed: ["force", "idleSeconds", "idle_seconds", "activate"])
        let idle = try fields.nonNegativeNumber("idleSeconds", "idle_seconds")
            ?? RelaunchGuard.defaultIdleThreshold
        return BridgeRelaunchRequest(force: try fields.bool("force"),
                                     idleSeconds: min(idle, idleSecondsRange.upperBound),
                                     activate: try fields.bool("activate"))
    }
}

/// 回應送出之後舊進程才開始退出。
public struct BridgeRelaunchPayload: Codable, Sendable, Equatable {
    public let status: String
    /// **舊**進程的 pid：呼叫者輪詢 `/health` 直到 pid 變了。
    public let pid: Int32
    public let buildId: String?
    public let windowCount: Int
    public let tabCount: Int

    public init(status: String = "relaunching", pid: Int32, buildId: String?,
                windowCount: Int, tabCount: Int) {
        self.status = status
        self.pid = pid
        self.buildId = buildId
        self.windowCount = windowCount
        self.tabCount = tabCount
    }
}

// MARK: - 結構化動作

/// `press` 的按鍵白名單。沒有修飾鍵組合：Agent 不可以觸發瀏覽器或系統的快捷鍵。
public enum BridgeKey: String, Sendable, Equatable, CaseIterable {
    case enter = "Enter"
    case tab = "Tab"
    case escape = "Escape"
    case backspace = "Backspace"
    case delete = "Delete"
    case space = "Space"
    case arrowUp = "ArrowUp"
    case arrowDown = "ArrowDown"
    case arrowLeft = "ArrowLeft"
    case arrowRight = "ArrowRight"
    case home = "Home"
    case end = "End"
    case pageUp = "PageUp"
    case pageDown = "PageDown"

    /// Windows 虛擬鍵碼、macOS 硬體鍵碼（`kVK_*`）、字元。
    public var codes: (windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16) {
        switch self {
        case .enter: return (13, 36, 13)
        case .tab: return (9, 48, 9)
        case .escape: return (27, 53, 0)
        case .backspace: return (8, 51, 0)
        case .delete: return (46, 117, 0)
        case .space: return (32, 49, 32)
        case .arrowLeft: return (37, 123, 0)
        case .arrowUp: return (38, 126, 0)
        case .arrowRight: return (39, 124, 0)
        case .arrowDown: return (40, 125, 0)
        case .home: return (36, 115, 0)
        case .end: return (35, 119, 0)
        case .pageUp: return (33, 116, 0)
        case .pageDown: return (34, 121, 0)
        }
    }
}

/// `POST /tabs/:id/act` 的 body。**嚴格**：未知動作或欄位、型別不對、明確 `null`、越界一律 400。
public enum BridgeActRequest: Sendable, Equatable {
    case navigate(URL)
    case reload
    case back
    case forward
    case click(ref: String)
    case type(ref: String, text: String, clear: Bool, submit: Bool)
    case press(BridgeKey)
    case scroll(dx: Int, dy: Int, ref: String?)
    case wait(ms: Int)

    public static let maxTextLength = 4096
    public static let maxScrollDelta = 50_000
    public static let maxWaitMilliseconds = 5_000

    public enum ParseError: Error, Equatable {
        case malformed(String)
    }

    public var name: String {
        switch self {
        case .navigate: return "navigate"
        case .reload: return "reload"
        case .back: return "back"
        case .forward: return "forward"
        case .click: return "click"
        case .type: return "type"
        case .press: return "press"
        case .scroll: return "scroll"
        case .wait: return "wait"
        }
    }

    /// 會引發頁面活動的動作，要等一下才收集 `newErrors`。
    public var triggersPageActivity: Bool {
        switch self {
        case .click, .type, .press, .navigate, .reload, .back, .forward: return true
        case .scroll, .wait: return false
        }
    }

    public static func parse(_ body: Data) throws -> BridgeActRequest {
        guard !body.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { throw ParseError.malformed("body must be a JSON object") }
        if let (key, _) = object.first(where: { $0.value is NSNull }) {
            throw ParseError.malformed("\(key) must not be null")
        }
        guard let raw = object["action"] else { throw ParseError.malformed("action is required") }
        guard let action = raw as? String else { throw ParseError.malformed("action must be a string") }

        func allow(_ keys: Set<String>) throws {
            if let extra = object.keys.filter({ $0 != "action" && !keys.contains($0) }).sorted().first {
                throw ParseError.malformed("unexpected field \"\(extra)\" for action \(action)")
            }
        }
        func ref(required: Bool) throws -> String? {
            guard let raw = object["ref"] else {
                if required { throw ParseError.malformed("ref is required") }
                return nil
            }
            guard let string = raw as? String, let key = PageSnapshotScript.normalizeRef(string) else {
                throw ParseError.malformed("ref must look like @e1")
            }
            return "@" + key
        }
        func bool(_ key: String) throws -> Bool {
            guard let raw = object[key] else { return false }
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw ParseError.malformed("\(key) must be a boolean")
            }
            return number.boolValue
        }
        func int(_ key: String, range: ClosedRange<Int>) throws -> Int? {
            guard let raw = object[key] else { return nil }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue == number.doubleValue.rounded(),
                  abs(number.doubleValue) <= 1e9
            else { throw ParseError.malformed("\(key) must be an integer") }
            let value = Int(number.doubleValue)
            guard range.contains(value) else {
                throw ParseError.malformed("\(key) must be within \(range.lowerBound)...\(range.upperBound)")
            }
            return value
        }

        switch action {
        case "navigate":
            try allow(["url"])
            guard let raw = object["url"] else { throw ParseError.malformed("url is required") }
            guard let string = raw as? String else { throw ParseError.malformed("url must be a string") }
            guard let url = BridgeCreateTabRequest.allowedURL(string),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
            else { throw ParseError.malformed("url must be http(s) with a host") }
            return .navigate(url)
        case "reload":
            try allow([])
            return .reload
        case "back":
            try allow([])
            return .back
        case "forward":
            try allow([])
            return .forward
        case "click":
            try allow(["ref"])
            return .click(ref: try ref(required: true)!)
        case "type":
            try allow(["ref", "text", "clear", "submit"])
            let target = try ref(required: true)!
            guard let raw = object["text"] else { throw ParseError.malformed("text is required") }
            guard let text = raw as? String else { throw ParseError.malformed("text must be a string") }
            guard text.count <= maxTextLength, text.utf16.count <= maxTextLength * 2 else {
                throw ParseError.malformed("text is too long (max \(maxTextLength) characters)")
            }
            return .type(ref: target, text: text, clear: try bool("clear"), submit: try bool("submit"))
        case "press":
            try allow(["key"])
            guard let raw = object["key"] else { throw ParseError.malformed("key is required") }
            guard let name = raw as? String, let key = BridgeKey(rawValue: name) else {
                let names = BridgeKey.allCases.map(\.rawValue).joined(separator: ", ")
                throw ParseError.malformed("key must be one of: \(names)")
            }
            return .press(key)
        case "scroll":
            try allow(["dx", "dy", "ref"])
            let bound = -maxScrollDelta...maxScrollDelta
            let dx = try int("dx", range: bound) ?? 0
            let dy = try int("dy", range: bound) ?? 0
            let target = try ref(required: false)
            guard dx != 0 || dy != 0 || target != nil else {
                throw ParseError.malformed("scroll needs dx, dy or ref")
            }
            return .scroll(dx: dx, dy: dy, ref: target)
        case "wait":
            try allow(["ms"])
            guard let ms = try int("ms", range: 0...maxWaitMilliseconds) else {
                throw ParseError.malformed("ms is required")
            }
            return .wait(ms: ms)
        default:
            throw ParseError.malformed(
                "unknown action (expected navigate, reload, back, forward, click, type, press, scroll or wait)")
        }
    }
}

public struct BridgeActResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let tabId: String
    public let action: String
    public let url: String
    /// 動作期間新增的 JS error 與失敗請求。沒有就不出現在 JSON 裡。
    public var newErrors: BridgeDeltaErrors?

    public init(ok: Bool = true, tabID: UUID, action: String, url: String,
                newErrors: BridgeDeltaErrors? = nil) {
        self.ok = ok
        self.tabId = tabID.uuidString
        self.action = action
        self.url = url
        self.newErrors = newErrors
    }
}

// MARK: - DevTools

public struct BridgeDeltaErrors: Codable, Equatable, Sendable {
    public let console: [DevToolsConsoleEntry]
    public let network: [DevToolsNetworkEntry]

    public init(console: [DevToolsConsoleEntry], network: [DevToolsNetworkEntry]) {
        self.console = console
        self.network = network
    }
}

/// `limit=1..100`（預設 50）。
private func parseLimit(_ query: [String: String]) throws -> Int {
    guard let raw = query["limit"], !raw.isEmpty else { return 50 }
    guard raw.count <= 3, raw.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(raw),
          (1...100).contains(value)
    else { throw BridgeBodyError.malformed("limit must be within 1...100") }
    return value
}

public struct BridgeConsoleQuery: Sendable, Equatable {
    /// `"error"`、`"warn"` 或 `"all"`。
    public let level: String
    public let limit: Int

    public static func parse(_ query: [String: String]) throws -> BridgeConsoleQuery {
        var level = "warn"
        if let raw = query["level"], !raw.isEmpty {
            switch raw.lowercased() {
            case "error", "errors": level = "error"
            case "warn", "warning", "warnings": level = "warn"
            case "all": level = "all"
            default: throw BridgeBodyError.malformed("level must be error, warn or all")
            }
        }
        return BridgeConsoleQuery(level: level, limit: try parseLimit(query))
    }
}

public struct BridgeNetworkQuery: Sendable, Equatable {
    public let failedOnly: Bool
    public let filter: String?
    public let limit: Int

    public static func parse(_ query: [String: String]) throws -> BridgeNetworkQuery {
        var failed = false
        if let raw = query["failed"] {
            switch raw.lowercased() {
            case "", "1", "true", "yes": failed = true
            case "0", "false", "no": failed = false
            default: throw BridgeBodyError.malformed("failed must be 1/true or 0/false")
            }
        }
        let filter = query["filter"].flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }
        return BridgeNetworkQuery(failedOnly: failed, filter: filter, limit: try parseLimit(query))
    }
}

public struct BridgeConsolePayload: Codable, Sendable, Equatable {
    public let tabId: String
    public let url: String
    public let level: String
    public let entries: [DevToolsConsoleEntry]

    public init(tabID: UUID, url: String, level: String, entries: [DevToolsConsoleEntry]) {
        self.tabId = tabID.uuidString
        self.url = url
        self.level = level
        self.entries = entries
    }
}

public struct BridgeNetworkPayload: Codable, Sendable, Equatable {
    public let tabId: String
    public let url: String
    public let entries: [DevToolsNetworkEntry]

    public init(tabID: UUID, url: String, entries: [DevToolsNetworkEntry]) {
        self.tabId = tabID.uuidString
        self.url = url
        self.entries = entries
    }
}

/// header 已脫敏；body 脫敏並截到 16 KB。
public struct BridgeNetworkBodyPayload: Codable, Sendable, Equatable {
    public let tabId: String
    public let id: String
    public let method: String
    public let url: String
    public let type: String
    public let status: Int
    public let statusText: String
    public let mimeType: String
    public let failed: Bool
    public let errorText: String?
    public let requestHeaders: [String: String]
    public let responseHeaders: [String: String]
    public let requestBody: String?
    public let responseBody: String?
    /// `responseBody` 是 base64（圖片等二進位內容）。
    public let base64Encoded: Bool
    public let truncated: Bool
    /// body 取不到的原因。
    public let note: String?

    public init(tabID: UUID, entry: DevToolsNetworkEntry, requestBody: String?, responseBody: String?,
                base64Encoded: Bool, truncated: Bool, note: String?) {
        self.tabId = tabID.uuidString
        self.id = entry.id
        self.method = entry.method
        self.url = entry.url
        self.type = entry.type
        self.status = entry.status
        self.statusText = entry.statusText
        self.mimeType = entry.mimeType
        self.failed = entry.failed
        self.errorText = entry.errorText
        self.requestHeaders = entry.requestHeaders
        self.responseHeaders = entry.responseHeaders
        self.requestBody = requestBody
        self.responseBody = responseBody
        self.base64Encoded = base64Encoded
        self.truncated = truncated
        self.note = note
    }

    /// CDP 的結果 → 脫敏、截斷後的 body，解析失敗回 `nil`。**base64 內容不脫敏，只截斷。**
    public static func parseBody(_ resultJSON: String?, key: String) -> (text: String, base64: Bool, truncated: Bool)? {
        guard let resultJSON,
              let object = (try? JSONSerialization.jsonObject(with: Data(resultJSON.utf8))) as? [String: Any],
              let raw = object[key] as? String
        else { return nil }
        let base64 = object["base64Encoded"] as? Bool ?? false
        let cut = DevToolsRedaction.truncateBody(base64 ? raw : DevToolsRedaction.redactBody(raw))
        return (cut.text, base64, cut.truncated)
    }
}

public struct BridgeDeleteTabResult: Sendable, Codable, Equatable {
    public let ok: Bool
    public let id: String
    public init(ok: Bool = true, id: UUID) {
        self.ok = ok
        self.id = id.uuidString
    }
}

public struct BridgePinsPayload: Sendable, Codable, Equatable {
    public let pins: [PinEntry]
    public init(pins: [PinEntry]) { self.pins = pins }
}

public struct BridgePinResult: Sendable, Codable, Equatable {
    public let ok: Bool
    public let pin: PinEntry
    public init(pin: PinEntry) {
        self.ok = true
        self.pin = pin
    }
}

public struct BridgeHealth: Sendable, Codable, Equatable {
    public let ok: Bool
    public let version: String
    /// 正在跑的 build（`Info.plist` 的 `ScopeBuildID`）。與磁碟上的不同 = 有新 build。
    public let buildId: String?
    public let pid: Int32?
    public let userActive: Bool?
    /// 這次啟動之後使用者還沒碰過 Scope 時是 nil。
    public let idleSeconds: Double?
    /// 正在跑的 .app。CLI 用它找磁碟上的 build：電腦上可以同時有幾份 Scope。
    public let appPath: String?

    public init(ok: Bool = true, version: String = "m7-m2", buildId: String? = nil, pid: Int32? = nil,
                userActive: Bool? = nil, idleSeconds: Double? = nil, appPath: String? = nil) {
        self.ok = ok
        self.version = version
        self.buildId = buildId
        self.pid = pid
        self.userActive = userActive
        self.idleSeconds = idleSeconds
        self.appPath = appPath
    }
}

public struct BridgeTabInfo: Sendable, Codable, Equatable {
    public let id: String
    public let index: Int
    public let title: String
    public let url: String
    public let isActive: Bool
    public let isLoading: Bool
    public let isHibernated: Bool
    public let scrollY: Double?
    public let control: TabControl
    public let origin: TabOrigin
    /// 顯示名，例如 `"iPhone 16 (393×852)"`；桌面是 `"desktop"`。
    public let viewport: String
    /// `ViewportPreset` 的 rawValue。
    public let viewportPreset: String

    public init(id: UUID, index: Int, title: String, url: String, isActive: Bool,
                isLoading: Bool, isHibernated: Bool, scrollY: Double?,
                control: TabControl = .manual, origin: TabOrigin = .user,
                viewport: String = "desktop", viewportPreset: String = "desktop") {
        self.id = id.uuidString
        self.index = index
        self.title = title
        self.url = url
        self.isActive = isActive
        self.isLoading = isLoading
        self.isHibernated = isHibernated
        self.scrollY = scrollY
        self.control = control
        self.origin = origin
        self.viewport = viewport
        self.viewportPreset = viewportPreset
    }
}

public struct BridgeActiveContext: Sendable, Codable, Equatable {
    public let id: String
    public let title: String
    public let url: String
    public let isLoading: Bool
    public let isHibernated: Bool
    public let jsAvailable: Bool
    public let scrollY: Double?
    public let scrollHeight: Int
    public let viewportHeight: Int
    public let selection: String
    public let text: String
    public let truncated: Bool

    /// `page == nil` 代表頁面讀不到（休眠、逾時）。
    public init(tab: BridgeTabInfo, page: ExtractedPageContext?) {
        self.id = tab.id
        self.title = tab.title
        self.url = tab.url
        self.isLoading = tab.isLoading
        self.isHibernated = tab.isHibernated
        self.jsAvailable = page != nil
        self.scrollY = page.map { Double($0.scrollY) } ?? tab.scrollY
        self.scrollHeight = page?.scrollHeight ?? 0
        self.viewportHeight = page?.viewportHeight ?? 0
        self.selection = page?.selection ?? ""
        self.text = page?.text ?? ""
        self.truncated = page?.truncated ?? false
    }
}

public struct BridgeErrorsPayload: Sendable, Codable, Equatable {
    public let tabId: String
    public let url: String
    public let console: [ConsoleEntry]
    public let network: [FailedRequestEntry]

    public init(tabID: UUID, url: String, console: [ConsoleEntry], network: [FailedRequestEntry]) {
        self.tabId = tabID.uuidString
        self.url = url
        self.console = console
        self.network = network
    }
}
