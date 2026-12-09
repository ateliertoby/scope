import Foundation

// M7 M1：Agent 原生 DevTools 的純邏輯部分（脫敏、CDP JSON 解析、每分頁環形緩衝）。
//
// 放在 `Browser`：這一層決定「Agent 看得到頁面的哪些東西」，所以每一條規則
// （哪些 header 要遮、body 截多長、錯誤怎樣算「新的」）都要能**不開 CEF** 就測到。
// `ScopeBrowserView.mm` 只負責把 CDP 事件的原始 bytes 搬過來。

// MARK: - 脫敏

public enum DevToolsRedaction {

    public static let placeholder = "[REDACTED]"

    /// 一律遮蔽的 header（比對時不分大小寫）。
    public static let sensitiveHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key",
        "x-auth-token", "x-csrf-token", "x-xsrf-token", "x-session-token",
    ]

    /// 長而獨特的字：key **包含**它就遮（`client_secret`、`X-Amz-Signature`、`sessionId`）。
    static let sensitiveSubstrings = [
        "token", "secret", "password", "passwd", "session", "signature", "jwt", "apikey",
        "api_key", "access_token", "refresh_token", "credential",
    ]

    /// 短而常見的字：只在 key 的某一**段**剛好等於它時才遮（`api_key`、`auth_code`、`sig`）。
    /// 用「包含」的話 `author`、`design`、`monkey`、`postcode` 全部會被誤遮，
    /// 而開發除錯最需要看的正是這些普通參數。
    static let sensitiveSegments: Set<String> = ["key", "auth", "code", "sig", "pwd"]

    /// query／表單 key 是不是敏感的。
    public static func isSensitiveKey(_ raw: String) -> Bool {
        let key = (raw.removingPercentEncoding ?? raw)
        let lower = key.lowercased()
        if sensitiveSubstrings.contains(where: { lower.contains($0) }) { return true }
        return segments(of: key).contains { sensitiveSegments.contains($0) }
    }

    /// `api_key` → `api`、`key`；`authCode` → `auth`、`code`；`user[pwd]` → `user`、`pwd`。
    static func segments(of key: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var previousLower = false
        for ch in key {
            if !(ch.isLetter || ch.isNumber) {
                if !current.isEmpty { parts.append(current.lowercased()) }
                current = ""
                previousLower = false
                continue
            }
            if ch.isUppercase && previousLower, !current.isEmpty {
                parts.append(current.lowercased())
                current = ""
            }
            current.append(ch)
            previousLower = ch.isLowercase || ch.isNumber
        }
        if !current.isEmpty { parts.append(current.lowercased()) }
        return parts
    }

    /// 敏感 header 的值換成 `[REDACTED]`。也順便限制數量與長度：
    /// header 來自頁面與伺服器，不可以變成由頁面控制的記憶體用量。
    public static func redactHeaders(_ headers: [String: String],
                                     maxCount: Int = 64, maxValueLength: Int = 1_000) -> [String: String] {
        var result: [String: String] = [:]
        for name in headers.keys.sorted().prefix(maxCount) {
            guard let value = headers[name] else { continue }
            if sensitiveHeaders.contains(name.lowercased()) {
                result[name] = placeholder
            } else {
                result[name] = value.count > maxValueLength ? String(value.prefix(maxValueLength)) + "…" : value
            }
        }
        return result
    }

    /// 遮蔽敏感 query 值，**保留**其他參數（`?page=2&filter=active` 是除錯要看的）。
    /// 也去掉 fragment 與 userinfo。`data:` 網址只留 MIME 前綴。
    public static func sanitizeURL(_ raw: String) -> String {
        if raw.hasPrefix("data:") {
            let head = raw.prefix(while: { $0 != "," && $0 != ";" })
            return String(head.prefix(64)) + ",…"
        }
        // 自己切 query 與 fragment：`[REDACTED]` 的方括號不是合法的 query 字元，
        // 塞回 `URLComponents.percentEncodedQuery` 會被拒絕。
        var base = Substring(raw)
        if let hash = base.firstIndex(of: "#") { base = base[..<hash] }
        var query: Substring?
        if let mark = base.firstIndex(of: "?") {
            query = base[base.index(after: mark)...]
            base = base[..<mark]
        }
        var result = String(base)
        if var components = URLComponents(string: result), components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
            result = components.string ?? result
        }
        if let query, !query.isEmpty {
            result += "?" + redactFormEncoded(String(query))
        }
        return String(result.prefix(2_048))
    }

    /// `a=1&token=x` → `a=1&token=[REDACTED]`（原樣保留未編碼／已編碼的寫法）。
    public static func redactFormEncoded(_ text: String) -> String {
        text.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let eq = pair.firstIndex(of: "=") else { return String(pair) }
            let key = String(pair[pair.startIndex..<eq])
            return isSensitiveKey(key.replacingOccurrences(of: "+", with: " "))
                ? key + "=" + placeholder
                : String(pair)
        }.joined(separator: "&")
    }

    /// JSON 字串值：`"password": "hunter2"` → `"password": "[REDACTED]"`。
    private static let jsonStringField = #""([^"\\]{1,128})"\s*:\s*"((?:[^"\\]|\\.)*)""#

    /// body 的脫敏：JSON 字串欄位與 `application/x-www-form-urlencoded`。
    /// 不追求完整（任意格式都可能藏秘密），但常見的登入／token 回應要遮得住。
    public static func redactBody(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            guard let regex = try? NSRegularExpression(pattern: jsonStringField) else { return text }
            let result = NSMutableString(string: text)
            // 由後往前換：前面的 NSRange 不受影響。
            for match in regex.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed()
            where isSensitiveKey(result.substring(with: match.range(at: 1))) {
                result.replaceCharacters(in: match.range(at: 2), with: placeholder)
            }
            return result as String
        }
        let looksFormEncoded = !trimmed.isEmpty && !trimmed.contains(where: { $0.isWhitespace || $0 == "<" })
            && trimmed.contains("=")
        return looksFormEncoded ? redactFormEncoded(text) : text
    }

    /// 以 UTF-8 bytes 計的截斷，不會切開一個 Unicode scalar。
    public static func truncateBody(_ text: String, maxBytes: Int = 16_384) -> (text: String, truncated: Bool) {
        guard text.utf8.count > maxBytes else { return (text, false) }
        var used = 0
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let width = UTF8.width(scalar)
            if used + width > maxBytes { break }
            used += width
            scalars.append(scalar)
        }
        return (String(scalars), true)
    }
}

// MARK: - 模型

/// 一條 console 訊息或未捕捉例外（CDP `Runtime.*`，或 `OnConsoleMessage` 的後備）。
public struct DevToolsConsoleEntry: Sendable, Equatable, Codable {
    public static let maxMessageLength = 4_000
    public static let maxStackFrames = 8

    public var seq: UInt64
    /// `"error"`、`"warning"`、`"log"`、`"info"`、`"debug"`。
    public let level: String
    public let message: String
    public let source: String
    /// 1 起算；不知道是 0。
    public let line: Int
    public let column: Int
    /// 最多 8 格：`"fn (url:line:col)"` 或 `"url:line:col"`。
    public let stack: [String]
    public let isException: Bool
    public let timestamp: TimeInterval

    public init(seq: UInt64 = 0, level: String, message: String, source: String, line: Int,
                column: Int = 0, stack: [String] = [], isException: Bool = false,
                timestamp: TimeInterval = Date().timeIntervalSince1970) {
        self.seq = seq
        self.level = level
        self.message = message.count > Self.maxMessageLength
            ? String(message.prefix(Self.maxMessageLength)) + "…" : message
        self.source = String(source.prefix(2_048))
        self.line = line
        self.column = column
        self.stack = Array(stack.prefix(Self.maxStackFrames))
        self.isException = isException
        self.timestamp = timestamp
    }

    public var isError: Bool { level == "error" }
    public var isWarningOrError: Bool { level == "error" || level == "warning" }
}

/// 一條網路請求（CDP `Network.*`）。URL 與 header 在進來時就已脫敏。
public struct DevToolsNetworkEntry: Sendable, Equatable, Codable {
    /// 最後一次**狀態改變**的序號（開始、失敗、完成都會更新），
    /// 所以「動作之前開始、動作之後失敗」的請求也算新的錯誤。
    public var seq: UInt64
    /// 每分頁的短 ID（`r1`、`r2`……），給 `net-body` 用。
    public let id: String
    public let cdpRequestID: String
    public let method: String
    public var url: String
    public var type: String
    /// 0 = 還沒有回應（或根本沒有）。
    public var status: Int
    public var statusText: String
    public var mimeType: String
    public var durationMS: Double
    public var encodedBytes: Int
    public var failed: Bool
    public var errorText: String?
    public var requestHeaders: [String: String]
    public var responseHeaders: [String: String]
    public let hasPostData: Bool
    public let timestamp: TimeInterval

    public init(seq: UInt64, id: String, cdpRequestID: String, method: String, url: String,
                type: String, status: Int = 0, statusText: String = "", mimeType: String = "",
                durationMS: Double = 0, encodedBytes: Int = 0, failed: Bool = false,
                errorText: String? = nil, requestHeaders: [String: String] = [:],
                responseHeaders: [String: String] = [:], hasPostData: Bool = false,
                timestamp: TimeInterval = Date().timeIntervalSince1970) {
        self.seq = seq
        self.id = id
        self.cdpRequestID = cdpRequestID
        self.method = method
        self.url = url
        self.type = type
        self.status = status
        self.statusText = statusText
        self.mimeType = mimeType
        self.durationMS = durationMS
        self.encodedBytes = encodedBytes
        self.failed = failed
        self.errorText = errorText
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.hasPostData = hasPostData
        self.timestamp = timestamp
    }

    /// `net-body` 的 ID 格式（`r` + 正整數）。之後會出現在 URL 路徑裡，所以嚴格。
    public static func isValidID(_ raw: String) -> Bool {
        guard raw.count >= 2, raw.count <= 10, raw.first == "r" else { return false }
        let digits = raw.dropFirst()
        return digits.first != "0" && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

// MARK: - CDP 解析

/// 解析後的 CDP 事件（只留 M7 需要的欄位）。
public enum CDPDevToolsEvent: Sendable, Equatable {
    case console(DevToolsConsoleEntry)
    case requestWillBeSent(Request)
    case responseReceived(Response)
    case loadingFinished(requestID: String, timestamp: Double, encodedBytes: Int)
    case loadingFailed(requestID: String, timestamp: Double, errorText: String, canceled: Bool)

    public struct Request: Sendable, Equatable {
        public let requestID: String
        public let loaderID: String
        public let method: String
        public let url: String
        public let type: String
        public let headers: [String: String]
        public let hasPostData: Bool
        /// CDP 的單調時鐘（秒），只用來算耗時。
        public let timestamp: Double
        /// 同一個 requestId 的轉址：上一跳的回應狀態。
        public let redirectStatus: Int?
    }

    public struct Response: Sendable, Equatable {
        public let requestID: String
        public let status: Int
        public let statusText: String
        public let mimeType: String
        public let type: String
        public let headers: [String: String]
    }
}

public enum CDPMessageParser {

    /// `nil` = 不是我們要的事件、格式不對，或者是 Scope 自己的 `SCOPE:` 通道。
    public static func parse(method: String, paramsJSON: Data,
                             now: TimeInterval = Date().timeIntervalSince1970) -> CDPDevToolsEvent? {
        guard let params = (try? JSONSerialization.jsonObject(with: paramsJSON)) as? [String: Any] else {
            return nil
        }
        switch method {
        case "Runtime.exceptionThrown": return exceptionThrown(params, now: now)
        case "Runtime.consoleAPICalled": return consoleAPICalled(params, now: now)
        case "Network.requestWillBeSent": return requestWillBeSent(params)
        case "Network.responseReceived": return responseReceived(params)
        case "Network.loadingFinished":
            guard let id = params["requestId"] as? String else { return nil }
            return .loadingFinished(requestID: id, timestamp: double(params["timestamp"]),
                                    encodedBytes: Int(double(params["encodedDataLength"])))
        case "Network.loadingFailed":
            guard let id = params["requestId"] as? String else { return nil }
            return .loadingFailed(requestID: id, timestamp: double(params["timestamp"]),
                                  errorText: String((params["errorText"] as? String ?? "failed").prefix(200)),
                                  canceled: params["canceled"] as? Bool ?? false)
        default:
            return nil
        }
    }

    /// Scope 自己的回程通道（捲動回報、JS 探針、批註）走 `console.log('SCOPE:…')`。
    public static func isInternalMessage(_ message: String) -> Bool {
        message.hasPrefix("SCOPE:")
    }

    // MARK: Runtime

    private static func exceptionThrown(_ params: [String: Any], now: TimeInterval) -> CDPDevToolsEvent? {
        guard let details = params["exceptionDetails"] as? [String: Any] else { return nil }
        let text = details["text"] as? String ?? "Uncaught"
        var detail = ""
        if let exception = details["exception"] as? [String: Any] {
            // `description` 是 "TypeError: x\n    at …"：第一行就是 OnConsoleMessage 的寫法。
            if let description = exception["description"] as? String {
                detail = description.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            } else {
                detail = formatRemoteObject(exception)
            }
        }
        let message = detail.isEmpty ? text : "\(text) \(detail)"
        guard !isInternalMessage(message) else { return nil }
        let frames = callFrames(details["stackTrace"])
        var source = details["url"] as? String ?? ""
        var line = int(details["lineNumber"]).map { $0 + 1 } ?? 0
        var column = int(details["columnNumber"]).map { $0 + 1 } ?? 0
        if source.isEmpty, let top = frames.first {
            source = top.url
            line = top.line
            column = top.column
        }
        return .console(DevToolsConsoleEntry(level: "error", message: message,
                                             source: DevToolsRedaction.sanitizeURL(source),
                                             line: line, column: column,
                                             stack: frames.map(\.formatted), isException: true,
                                             timestamp: now))
    }

    private static func consoleAPICalled(_ params: [String: Any], now: TimeInterval) -> CDPDevToolsEvent? {
        let type = params["type"] as? String ?? "log"
        // 這些沒有內容，只會佔掉環的位置。
        if ["clear", "endGroup", "profile", "profileEnd"].contains(type) { return nil }
        let level = consoleLevel(type)
        let args = params["args"] as? [[String: Any]] ?? []
        var message = args.map(formatRemoteObject).joined(separator: " ")
        if type == "assert" {
            message = message.isEmpty ? "Assertion failed" : "Assertion failed: \(message)"
        }
        guard !isInternalMessage(message) else { return nil }
        let frames = callFrames(params["stackTrace"])
        let top = frames.first
        let wantsStack = level == "error" || level == "warning" || type == "trace"
        return .console(DevToolsConsoleEntry(level: level, message: message,
                                             source: DevToolsRedaction.sanitizeURL(top?.url ?? ""),
                                             line: top?.line ?? 0, column: top?.column ?? 0,
                                             stack: wantsStack ? frames.map(\.formatted) : [],
                                             isException: false, timestamp: now))
    }

    /// CDP `type` → 我們的五個級別。
    public static func consoleLevel(_ type: String) -> String {
        switch type {
        case "error", "assert": return "error"
        case "warning": return "warning"
        case "info": return "info"
        case "debug", "trace": return "debug"
        default: return "log"
        }
    }

    struct Frame {
        let function: String
        let url: String
        let line: Int
        let column: Int

        var formatted: String {
            let location = "\(url.isEmpty ? "<anonymous>" : url):\(line):\(column)"
            return function.isEmpty ? location : "\(function) (\(location))"
        }
    }

    private static func callFrames(_ raw: Any?) -> [Frame] {
        guard let trace = raw as? [String: Any], let frames = trace["callFrames"] as? [[String: Any]] else {
            return []
        }
        return frames.prefix(DevToolsConsoleEntry.maxStackFrames).map { frame in
            Frame(function: String((frame["functionName"] as? String ?? "").prefix(200)),
                  url: DevToolsRedaction.sanitizeURL(frame["url"] as? String ?? ""),
                  line: (int(frame["lineNumber"]) ?? -1) + 1,
                  column: (int(frame["columnNumber"]) ?? -1) + 1)
        }
    }

    /// CDP `RemoteObject` → 一段可讀文字（字串原樣，數字／bool 用值，物件用預覽）。
    static func formatRemoteObject(_ object: [String: Any]) -> String {
        let type = object["type"] as? String ?? ""
        if type == "string", let value = object["value"] as? String { return value }
        if type == "undefined" { return "undefined" }
        if object["subtype"] as? String == "null" { return "null" }
        if let unserializable = object["unserializableValue"] as? String { return unserializable }
        if type == "number" || type == "boolean" || type == "bigint", let value = object["value"] {
            if let number = value as? NSNumber {
                return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false")
                    : number.stringValue
            }
            return "\(value)"
        }
        if object["subtype"] as? String != "error", let preview = object["preview"] as? [String: Any],
           let formatted = formatPreview(preview) {
            return formatted
        }
        if let description = object["description"] as? String { return description }
        if let value = object["value"] { return "\(value)" }
        return type
    }

    private static func formatPreview(_ preview: [String: Any]) -> String? {
        guard let properties = preview["properties"] as? [[String: Any]] else { return nil }
        let isArray = preview["subtype"] as? String == "array"
        let parts = properties.map { property -> String in
            let name = property["name"] as? String ?? ""
            var value = property["value"] as? String ?? (property["type"] as? String ?? "")
            if property["type"] as? String == "string" { value = "\"\(value)\"" }
            return isArray ? value : "\(name): \(value)"
        }
        let overflow = preview["overflow"] as? Bool == true ? ", …" : ""
        let body = parts.joined(separator: ", ") + overflow
        return isArray ? "[\(body)]" : "{\(body)}"
    }

    // MARK: Network

    private static func requestWillBeSent(_ params: [String: Any]) -> CDPDevToolsEvent? {
        guard let id = params["requestId"] as? String,
              let request = params["request"] as? [String: Any],
              let url = request["url"] as? String
        else { return nil }
        // `data:` 沒有網路往返，而且可以很大。
        if url.hasPrefix("data:") { return nil }
        let redirect = (params["redirectResponse"] as? [String: Any]).flatMap { int($0["status"]) }
        return .requestWillBeSent(.init(
            requestID: id,
            loaderID: params["loaderId"] as? String ?? "",
            method: String((request["method"] as? String ?? "GET").prefix(16)),
            url: DevToolsRedaction.sanitizeURL(url),
            type: (params["type"] as? String ?? "other").lowercased(),
            headers: DevToolsRedaction.redactHeaders(headers(request["headers"])),
            hasPostData: request["hasPostData"] as? Bool ?? (request["postData"] != nil),
            timestamp: double(params["timestamp"]),
            redirectStatus: redirect))
    }

    private static func responseReceived(_ params: [String: Any]) -> CDPDevToolsEvent? {
        guard let id = params["requestId"] as? String,
              let response = params["response"] as? [String: Any]
        else { return nil }
        return .responseReceived(.init(
            requestID: id,
            status: int(response["status"]) ?? 0,
            statusText: String((response["statusText"] as? String ?? "").prefix(200)),
            mimeType: String((response["mimeType"] as? String ?? "").prefix(200)),
            type: (params["type"] as? String ?? "").lowercased(),
            headers: DevToolsRedaction.redactHeaders(headers(response["headers"]))))
    }

    private static func headers(_ raw: Any?) -> [String: String] {
        guard let object = raw as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in object {
            result[key] = value as? String ?? "\(value)"
        }
        return result
    }

    private static func int(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, number.doubleValue.isFinite else { return nil }
        return Int(exactly: number.doubleValue.rounded())
    }

    private static func double(_ raw: Any?) -> Double {
        guard let number = raw as? NSNumber, number.doubleValue.isFinite else { return 0 }
        return number.doubleValue
    }
}

// MARK: - 每分頁的環

/// 每個分頁最近 100 條 console 與 100 條網路請求，加上單調遞增的序號。
///
/// 主執行緒使用（CDP 事件、console 回呼與 bridge 的讀取都在主執行緒），不加鎖。
@MainActor
public final class TabDevToolsStore {

    public static let consoleCapacity = 100
    public static let networkCapacity = 100
    /// `OnConsoleMessage` 與 CDP `Runtime.*` 對同一條訊息的配對時限。
    public static let dedupWindow: TimeInterval = 1.0

    private struct ConsoleRecord {
        var entry: DevToolsConsoleEntry
        /// 來自 `OnConsoleMessage`（沒有 stack）。
        var fromFallback: Bool
        /// 已經與另一個來源配對過（不可以再配一次）。
        var paired: Bool
    }

    private struct NetworkRecord {
        var entry: DevToolsNetworkEntry
        let loaderID: String
        /// CDP 的單調時鐘（秒）。
        let startTime: Double
    }

    private struct TabState {
        var console: [ConsoleRecord] = []
        var network: [NetworkRecord] = []
        /// 短 ID 的計數器：導航清空時**不**歸零，舊的 `r3` 永遠不會指到新請求。
        var nextRequestNumber = 1
        /// 上一次清空之後出現的最新 `Document` 請求的 loaderId。
        var pendingDocumentLoaderID: String?
    }

    private var tabs: [UUID: TabState] = [:]
    private var consoleSeq: UInt64 = 0
    private var networkSeq: UInt64 = 0
    private let now: () -> TimeInterval

    public init(now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.now = now
    }

    // MARK: 寫入

    public func recordCDPEvent(_ event: CDPDevToolsEvent, for tabID: UUID) {
        var state = tabs[tabID] ?? TabState()
        defer { tabs[tabID] = state }
        switch event {
        case .console(let entry):
            recordCDPConsole(entry, in: &state)
        case .requestWillBeSent(let request):
            if let index = state.network.lastIndex(where: { $0.entry.cdpRequestID == request.requestID }),
               let status = request.redirectStatus {
                // 轉址：同一個 requestId 的上一跳到此為止。
                networkSeq += 1
                state.network[index].entry.seq = networkSeq
                state.network[index].entry.status = status
                state.network[index].entry.durationMS = duration(from: state.network[index].startTime,
                                                                 to: request.timestamp)
            }
            if request.type == "document" { state.pendingDocumentLoaderID = request.loaderID }
            networkSeq += 1
            let id = "r\(state.nextRequestNumber)"
            state.nextRequestNumber += 1
            state.network.append(NetworkRecord(
                entry: DevToolsNetworkEntry(seq: networkSeq, id: id, cdpRequestID: request.requestID,
                                            method: request.method, url: request.url, type: request.type,
                                            requestHeaders: request.headers, hasPostData: request.hasPostData,
                                            timestamp: now()),
                loaderID: request.loaderID, startTime: request.timestamp))
            if state.network.count > Self.networkCapacity {
                state.network.removeFirst(state.network.count - Self.networkCapacity)
            }
        case .responseReceived(let response):
            guard let index = activeRequestIndex(response.requestID, in: state) else { return }
            var entry = state.network[index].entry
            entry.status = response.status
            entry.statusText = response.statusText
            entry.mimeType = response.mimeType
            if !response.type.isEmpty { entry.type = response.type }
            entry.responseHeaders = response.headers
            if response.status >= 400 {
                entry.failed = true
                networkSeq += 1
                entry.seq = networkSeq
            }
            state.network[index].entry = entry
        case .loadingFinished(let requestID, let timestamp, let bytes):
            guard let index = activeRequestIndex(requestID, in: state) else { return }
            networkSeq += 1
            state.network[index].entry.seq = networkSeq
            state.network[index].entry.encodedBytes = bytes
            state.network[index].entry.durationMS = duration(from: state.network[index].startTime, to: timestamp)
        case .loadingFailed(let requestID, let timestamp, let errorText, let canceled):
            guard let index = activeRequestIndex(requestID, in: state) else { return }
            networkSeq += 1
            state.network[index].entry.seq = networkSeq
            state.network[index].entry.errorText = errorText
            state.network[index].entry.durationMS = duration(from: state.network[index].startTime, to: timestamp)
            // 被取消（換頁、使用者按停止）不是錯誤，與 `IsBenignLoadError` 同一個判斷。
            if !canceled { state.network[index].entry.failed = true }
        }
    }

    /// `OnConsoleMessage` 的後備（只有 warning／error）。CDP 已經記了同一條就不重複。
    public func recordConsoleFallback(level: String, message: String, source: String, line: Int,
                                      for tabID: UUID) {
        guard !CDPMessageParser.isInternalMessage(message) else { return }
        var state = tabs[tabID] ?? TabState()
        defer { tabs[tabID] = state }
        let candidate = DevToolsConsoleEntry(level: level, message: message,
                                             source: DevToolsRedaction.sanitizeURL(source),
                                             line: line, timestamp: now())
        if let index = pairIndex(for: candidate, in: state, fromFallback: false) {
            state.console[index].paired = true
            return
        }
        appendConsole(ConsoleRecord(entry: candidate, fromFallback: true, paired: false), to: &state)
    }

    /// 導航開始：上一頁的紀錄不屬於這一頁。序號**不**歸零（進行中的 delta 游標仍然有效）。
    ///
    /// 例外：導航本身的 `Document` 請求（與同一個 loader 的子資源）比
    /// `OnLoadStart` 更早送出，清掉的話新頁面的主文件 404 就看不到了。
    public func clear(for tabID: UUID) {
        guard var state = tabs[tabID] else { return }
        state.console.removeAll()
        if let loader = state.pendingDocumentLoaderID, !loader.isEmpty {
            state.network.removeAll { $0.loaderID != loader }
        } else {
            state.network.removeAll()
        }
        state.pendingDocumentLoaderID = nil
        tabs[tabID] = state
    }

    public func remove(tabID: UUID) {
        tabs.removeValue(forKey: tabID)
    }

    // MARK: 讀取

    /// `level`：`"error"` 只要 error；`"warn"`（預設）error + warning；`"all"` 全部。
    /// 回傳最新的 `limit` 條，由舊到新。
    public func consoleEntries(for tabID: UUID, level: String = "warn", limit: Int = 50) -> [DevToolsConsoleEntry] {
        let all = (tabs[tabID]?.console ?? []).map(\.entry)
        let filtered: [DevToolsConsoleEntry]
        switch level {
        case "error": filtered = all.filter(\.isError)
        case "all": filtered = all
        default: filtered = all.filter(\.isWarningOrError)
        }
        return Array(filtered.suffix(max(0, limit)))
    }

    /// `filter`：網址（不分大小寫）的子字串。回傳最新的 `limit` 條，由舊到新。
    public func networkEntries(for tabID: UUID, failedOnly: Bool = false, filter: String? = nil,
                               limit: Int = 50) -> [DevToolsNetworkEntry] {
        var entries = (tabs[tabID]?.network ?? []).map(\.entry)
        if failedOnly { entries = entries.filter(\.failed) }
        if let filter, !filter.isEmpty {
            entries = entries.filter { $0.url.range(of: filter, options: .caseInsensitive) != nil }
        }
        return Array(entries.suffix(max(0, limit)))
    }

    public func networkEntry(for tabID: UUID, id: String) -> DevToolsNetworkEntry? {
        tabs[tabID]?.network.last(where: { $0.entry.id == id })?.entry
    }

    /// 這個分頁收過 CDP 網路事件（`errors` 端點據此決定用 CDP 還是觀察層的失敗請求）。
    public func hasNetworkCapture(for tabID: UUID) -> Bool {
        tabs[tabID]?.nextRequestNumber ?? 1 > 1
    }

    /// 動作開始前記下的游標。序號全 store 共用、單調遞增，所以對每個分頁都成立。
    public func currentCursors(for tabID: UUID) -> (consoleSeq: UInt64, networkSeq: UInt64) {
        (consoleSeq, networkSeq)
    }

    /// 游標之後新增的 console error 與失敗請求。兩邊都沒有就回 `nil`。
    public func deltaErrors(for tabID: UUID, sinceConsoleSeq: UInt64,
                            sinceNetworkSeq: UInt64) -> BridgeDeltaErrors? {
        guard let state = tabs[tabID] else { return nil }
        let console = state.console.map(\.entry).filter { $0.isError && $0.seq > sinceConsoleSeq }
        let network = state.network.map(\.entry).filter { $0.failed && $0.seq > sinceNetworkSeq }
        guard !console.isEmpty || !network.isEmpty else { return nil }
        return BridgeDeltaErrors(console: console, network: network)
    }

    /// 這一頁的錯誤數（console error + 失敗請求）。工具列徽章用。
    public func errorCount(for tabID: UUID) -> Int {
        guard let state = tabs[tabID] else { return 0 }
        return state.console.lazy.filter(\.entry.isError).count
            + state.network.lazy.filter(\.entry.failed).count
    }

    public var tabCount: Int { tabs.count }

    // MARK: 內部

    private func recordCDPConsole(_ entry: DevToolsConsoleEntry, in state: inout TabState) {
        if entry.isWarningOrError, let index = pairIndex(for: entry, in: state, fromFallback: true) {
            // 後備先到：換成帶 stack 的版本，保留原本的序號（游標不受影響）。
            var replacement = entry
            replacement.seq = state.console[index].entry.seq
            state.console[index] = ConsoleRecord(entry: replacement, fromFallback: false, paired: true)
            return
        }
        appendConsole(ConsoleRecord(entry: entry, fromFallback: false, paired: false), to: &state)
    }

    /// 找另一個來源、未配對、時限內、看起來是同一條的紀錄。
    /// 「同一條」：級別相同，而且訊息相同或位置（來源 + 行）相同 ——
    /// 物件參數在兩邊的字串寫法不一樣，只比訊息會重複計數。
    private func pairIndex(for entry: DevToolsConsoleEntry, in state: TabState, fromFallback: Bool) -> Int? {
        let cutoff = entry.timestamp - Self.dedupWindow
        for index in state.console.indices.reversed() {
            let record = state.console[index]
            if record.entry.timestamp < cutoff { break }
            guard record.fromFallback == fromFallback, !record.paired,
                  record.entry.level == entry.level else { continue }
            let samePlace = !entry.source.isEmpty && entry.line > 0
                && record.entry.source == entry.source && record.entry.line == entry.line
            if record.entry.message == entry.message || samePlace { return index }
        }
        return nil
    }

    private func appendConsole(_ record: ConsoleRecord, to state: inout TabState) {
        consoleSeq += 1
        var record = record
        record.entry.seq = consoleSeq
        state.console.append(record)
        guard state.console.count > Self.consoleCapacity else { return }
        // 先丟最舊的 log／info／debug：洗版的 `console.log` 不可以把錯誤擠掉。
        if let noisy = state.console.firstIndex(where: { !$0.entry.isWarningOrError }) {
            state.console.remove(at: noisy)
        } else {
            state.console.removeFirst()
        }
    }

    /// 還沒有結束的那一條（轉址會讓同一個 requestId 有多條）。
    private func activeRequestIndex(_ requestID: String, in state: TabState) -> Int? {
        state.network.lastIndex { $0.entry.cdpRequestID == requestID }
    }

    private func duration(from start: Double, to end: Double) -> Double {
        guard start > 0, end >= start else { return 0.001 }
        return max(0.001, (end - start) * 1000)
    }
}
