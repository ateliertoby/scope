import Foundation

/// 網址消毒與主機解析。用字串手術而不是 `URLComponents`：畸形網址也要有保守而可預測的結果。
public enum URLSanitizer {

    /// 去掉 query 與 fragment。事件進入聚合層時就要做，令原始網址不會留在記憶體或 log。
    public static func sanitize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped: String
        if let cut = trimmed.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            stripped = String(trimmed[..<cut])
        } else {
            stripped = trimmed
        }
        return collapseLocalFile(stripped)
    }

    /// 隱私：`file://` 只留檔名，不洩漏本機目錄結構。
    private static func collapseLocalFile(_ url: String) -> String {
        guard url.lowercased().hasPrefix("file:") else { return url }
        guard let slash = url.lastIndex(of: "/") else { return "file:" }
        let name = String(url[url.index(after: slash)...])
        return name.isEmpty ? "file:" : "file://\(name)"
    }

    /// `scheme://host[:port]`，主機小寫、不含 userinfo。沒有 `://` 的（`about:`、`data:`）回 `scheme:`。
    public static func origin(_ raw: String) -> String {
        let clean = sanitize(raw)
        guard let separator = clean.range(of: "://") else {
            if let colon = clean.firstIndex(of: ":") {
                return String(clean[..<colon]).lowercased() + ":"
            }
            return "(unknown)"
        }
        let scheme = clean[..<separator.lowerBound].lowercased()
        // 所有本機檔案歸為同一個來源，不因檔名拆開。
        if scheme == "file" {
            return "file:"
        }
        let rest = clean[separator.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "\\" }
        // 去掉 `user:password@`：報告裡不可以出現帳號密碼。
        let hostPort = authority.split(separator: "@").last.map(String.init) ?? ""
        return "\(scheme)://\(hostPort.lowercased())"
    }

    /// 小寫主機名，去尾點、埠與 IPv6 方括號。取不到回空字串。
    public static func host(_ raw: String) -> String {
        let clean = sanitize(raw)
        guard let separator = clean.range(of: "://") else {
            return ""
        }
        let rest = clean[separator.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "\\" }
        var hostPort = authority.split(separator: "@").last.map(String.init) ?? ""
        if hostPort.hasPrefix("[") {
            // IPv6（`[::1]:8080`）裡面的冒號不是埠分隔符。
            if let close = hostPort.firstIndex(of: "]") {
                let start = hostPort.index(after: hostPort.startIndex)
                hostPort = String(hostPort[start..<close])
            }
        } else if let colon = hostPort.lastIndex(of: ":") {
            hostPort = String(hostPort[..<colon])
        }
        var result = hostPort.lowercased()
        while result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }

    /// IP 字面值不適用後綴比對。IPv4 或 IPv6。
    public static func isIPLiteral(_ host: String) -> Bool {
        if host.contains(":") {
            return true
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return false
        }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, let value = Int(part) else { return false }
            return value >= 0 && value <= 255
        }
    }
}

/// 「第三方」的判定。沒有 Public Suffix List，用後綴相等近似同站，
/// 所以會**低估**第三方（`example.co.uk` 與 `co.uk` 被當成同站）。
public enum SiteRelation {

    public static func isSameSite(firstParty: String, request: String) -> Bool {
        let base = URLSanitizer.host(firstParty)
        let target = URLSanitizer.host(request)
        // 任何一邊解析不到主機 → 當第一方。
        if base.isEmpty || target.isEmpty {
            return true
        }
        if base == target {
            return true
        }
        if URLSanitizer.isIPLiteral(base) || URLSanitizer.isIPLiteral(target) {
            return false
        }
        return target.hasSuffix("." + base) || base.hasSuffix("." + target)
    }
}
