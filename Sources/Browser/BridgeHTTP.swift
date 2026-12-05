import Foundation
import Security

// M4 M2：本機 Agent Bridge 的純邏輯部分（token、HTTP 解析、安全閘、回應序列化）。
//
// 放在 `Browser` 而不是 Shell：這一層決定「誰可以讀使用者的頁面」，
// 所以每一條規則都要能**不開 socket** 就測到。Shell 的 `AgentBridgeServer`
// 只負責搬 bytes，不做任何判斷。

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

    /// 寫 token：父目錄 `0700`，檔案**一出生就是** `0600`，最後原子 `rename`。
    ///
    /// 為甚麼不是 `Data.write(to:options:.atomic)` 再 `chmod`：那樣中間有一段
    /// 時間檔案是 `0644`（umask 決定），同一台機的其他使用者可以在那一刻讀到。
    /// `open(..., 0600)` 令檔案在任何時刻都不可被別人讀。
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
        // umask 只會拿走權限，不會加；但明確 fchmod 一次，不依賴這個推理。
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

    /// 讀回 token（去掉行尾）。檔案不在／讀不到回 nil。
    public static func readToken(at url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// 常數時間比較：執行時間只取決於**較長**那一邊的長度，不取決於第幾個字元不同。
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

/// Bridge 要不要開、開在哪。
public struct BridgeConfig: Sendable, Equatable {
    public static let defaultPort: UInt16 = 19222

    public let enabled: Bool
    public let port: UInt16
    public let tokenPath: URL
    /// 為甚麼停用（log 用）。`enabled == true` 時為 nil。
    public let disabledReason: String?

    /// 診斷／探針模式的環境變數特徵。
    ///
    /// 為甚麼診斷模式預設不開：回歸腳本會在使用者自己的 Scope 開著時
    /// 再起一個實例。兩個都開的話，第二個要不是搶不到 port，就是**覆寫使用者
    /// 正在用的 token**（令 `scope-ctx` 突然 401）。要在診斷裡驗 bridge，
    /// 明確設 `SCOPE_BRIDGE_PORT` 即可。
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
            // 明確指定 port = 明確要它，診斷模式也開。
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
    /// 只有 `PATCH` 會有（`GET` 永遠是空的）。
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
    /// 標頭還沒收完，繼續讀。
    case incomplete
    case complete(BridgeRequest)
    /// 不合法：回這個回應然後關連線。
    case failure(BridgeHTTPResponse)
}

public enum BridgeHTTPParser {

    /// 整個請求（標頭 + body）的上限。M3 的 body 只有 `PATCH /pins/:id` 的
    /// `{"status","note"}`（note 上限 2000 字），16 KB 綽綽有餘。
    public static let maxRequestSize = 16 * 1024

    /// 這三個標頭出現兩次就拒絕：哪一個「才算數」是代理與伺服器之間
    /// 經典的分歧點（request smuggling 的起點）。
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

        // chunked 一律不收（不論方法）：body 長度只由 Content-Length 決定，
        // 「兩種長度定義互相矛盾」是 request smuggling 的另一個起點。
        if headers["transfer-encoding"] != nil {
            return .failure(.error(status: 400, message: "transfer-encoding is not supported"))
        }
        let body = data[end.upperBound...]
        let path = components.path.isEmpty ? "/" : components.path

        // 只有 PATCH 可以帶 body（M3：`PATCH /pins/:id`）。其他方法維持 M2：
        // 拒絕任何 trailing bytes 或非零 Content-Length。方法本身合不合法由安全閘決定
        // （token 驗過之前不透露哪些方法存在）。
        guard method == "PATCH" else {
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

        // PATCH：Content-Length 必須是純數字（`Int("+5")` 也會過，所以逐字檢查）。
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

    /// `nil` = 放行；否則回這個錯誤。
    ///
    /// 次序是刻意的：先擋「這是瀏覽器發出的請求」（Origin、Host），
    /// 再驗 token，最後才看方法 —— 沒有 token 的人不該知道哪些方法存在。
    public static func validate(request: BridgeRequest,
                                expectedToken: String,
                                port: UInt16) -> BridgeHTTPResponse? {
        // 1. 有 Origin（即使空字串）= 網頁或異常客戶端。CLI 與 Agent 不送它。
        if request.headers["origin"] != nil {
            return .error(status: 403, message: "cross-origin requests are not allowed")
        }

        // 2. Host 必須是我們自己（擋 DNS rebinding：evil.com 解析到 127.0.0.1 時，
        //    瀏覽器送的 Host 仍然是 evil.com）。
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

        // 4. GET 到處都可以；唯一會寫的是 `PATCH /pins/:id`（改 pin 的 status／note）。
        switch request.method {
        case "GET":
            return nil
        case "PATCH":
            if case .patchPin = BridgeRoute(method: "PATCH", path: request.path) { return nil }
            return .error(status: 405, message: "method not allowed")
        default:
            return .error(status: 405, message: "method not allowed")
        }
    }

    public static func isAllowedHost(_ raw: String, port: UInt16) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        return ["127.0.0.1:\(port)", "localhost:\(port)", "127.0.0.1", "localhost"].contains(host)
    }

    /// `Bearer <token>`（scheme 不分大小寫，token 原樣）。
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

    public init(status: Int, contentType: String, body: Data) {
        self.status = status
        self.contentType = contentType
        self.body = body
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

    public static func error(status: Int, message: String) -> BridgeHTTPResponse {
        struct Payload: Encodable {
            let ok: Bool
            let error: String
            let status: Int
        }
        let data = (try? encoder.encode(Payload(ok: false, error: message, status: status))) ?? Data()
        return BridgeHTTPResponse(status: status, contentType: "application/json; charset=utf-8",
                                  body: data)
    }

    public static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    /// 完整的 HTTP/1.1 回應。**刻意沒有** `Access-Control-Allow-*`：
    /// 瀏覽器裡的頁面不應該讀得到這些回應。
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
            head += "Allow: GET\r\n"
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
    case notFound

    /// GET 的路由（M2 的介面，保留給既有呼叫者）。
    public init(path: String) {
        self.init(method: "GET", path: path)
    }

    /// pin ID 在這裡就驗格式（`p` + 三位以上數字）：之後會被拿去組檔案路徑。
    public init(method: String, path: String) {
        var normalized = path
        while normalized.count > 1, normalized.hasSuffix("/") { normalized.removeLast() }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false).dropFirst()

        if method == "PATCH" {
            if segments.count == 2, segments.first == "pins", PinStore.isValidID(String(segments.last!)) {
                self = .patchPin(String(segments.last!))
            } else {
                self = .notFound
            }
            return
        }
        switch normalized {
        case "/health": self = .health
        case "/tabs": self = .tabs
        case "/active": self = .active
        case "/active/errors": self = .activeErrors
        case "/active/screenshot": self = .activeScreenshot
        case "/pins": self = .pins
        default:
            let parts = Array(segments)
            if parts.count == 3, parts[0] == "pins", parts[2] == "shot", PinStore.isValidID(String(parts[1])) {
                self = .pinShot(String(parts[1]))
            } else {
                self = .notFound
            }
        }
    }
}

/// `PATCH /pins/:id` 的 body。兩個欄位都可省，但至少要有一個。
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
    public init(ok: Bool = true, version: String = "m4-m3") {
        self.ok = ok
        self.version = version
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

    public init(id: UUID, index: Int, title: String, url: String, isActive: Bool,
                isLoading: Bool, isHibernated: Bool, scrollY: Double?) {
        self.id = id.uuidString
        self.index = index
        self.title = title
        self.url = url
        self.isActive = isActive
        self.isLoading = isLoading
        self.isHibernated = isHibernated
        self.scrollY = scrollY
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

    /// 頁面讀不到（休眠、逾時）時 `page == nil`：只回分頁的中繼資料。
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
