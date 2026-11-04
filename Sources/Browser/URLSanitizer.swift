import Foundation

/// 網址消毒與主機解析（M2 D7）。
///
/// 為什麼是字串手術而不是 `URLComponents`：`URL(string:)` 對畸形網址會回 nil
/// 或自行「修正」，而消毒器的失敗模式必須是**保守但可預測**的 —— 寧願少顯示
/// 一條路徑，也不要在報告裡留下一段 query string。這些函式全部是純函式，
/// 全部有測試，包括幾個看起來很蠢但真的會出事的輸入。
public enum URLSanitizer {

    /// 去掉 query 與 fragment。
    ///
    /// 這是 D7 的核心：報告、匯出、畫面上一律用消毒後的網址。做在「事件進入
    /// 聚合層」那一刻而不是「匯出」那一刻，是因為中間任何一個環節（log、
    /// crash report、未來的除錯輸出）都可能把記憶體裡的東西印出去。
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

    /// `file://` 只留檔名（D7）。
    ///
    /// **這一條是 C4 實測撞出來的**：報告的「最慢資源」裡出現了
    /// `file:///Users/<用戶名>/WorkBuddy/<專案>/…/newtab.html` —— 我們自己
    /// 的新分頁。那不是網頁的問題，是報告把本機目錄結構帶出去了。
    ///
    /// 為什麼不是「跳過 file://」：跳過就等於從報告裡消失，而「這一頁載入了
    /// 一個本機檔案」是有用的資訊（使用者要知道自己在看本機東西）。留檔名
    /// 兩者兼得 —— 知道有這個檔案，但不知道它在哪。
    private static func collapseLocalFile(_ url: String) -> String {
        guard url.lowercased().hasPrefix("file:") else { return url }
        guard let slash = url.lastIndex(of: "/") else { return "file:" }
        let name = String(url[url.index(after: slash)...])
        return name.isEmpty ? "file:" : "file://\(name)"
    }

    /// `scheme://host[:port]`，主機小寫、不含 userinfo。
    ///
    /// 沒有 `://` 的（`about:`、`data:`、`blob:`、`file:`）回 `scheme:`，
    /// 而不是空字串 —— 空字串會令這一類請求在來源排行裡靜靜消失。
    public static func origin(_ raw: String) -> String {
        let clean = sanitize(raw)
        guard let separator = clean.range(of: "://") else {
            if let colon = clean.firstIndex(of: ":") {
                return String(clean[..<colon]).lowercased() + ":"
            }
            return "(unknown)"
        }
        let scheme = clean[..<separator.lowerBound].lowercased()
        // `file://` 已經被 `sanitize` 收成 `file://<檔名>`，但來源分組不應該
        // 因為檔名不同而拆成幾十條 —— 「本機檔案」就是一個來源。
        if scheme == "file" {
            return "file:"
        }
        let rest = clean[separator.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "\\" }
        // 去掉 `user:password@`。報告裡不應該出現帳號，更不應該出現密碼。
        let hostPort = authority.split(separator: "@").last.map(String.init) ?? ""
        return "\(scheme)://\(hostPort.lowercased())"
    }

    /// 只取主機名：小寫、去尾點、去埠、去 IPv6 的方括號。
    ///
    /// 取不到（不是絕對網址）回空字串，呼叫端要自己決定怎樣處理「沒有主機」。
    public static func host(_ raw: String) -> String {
        let clean = sanitize(raw)
        guard let separator = clean.range(of: "://") else {
            return ""
        }
        let rest = clean[separator.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "\\" }
        var hostPort = authority.split(separator: "@").last.map(String.init) ?? ""
        if hostPort.hasPrefix("[") {
            // IPv6：`[::1]:8080` —— 裡面的冒號不是埠分隔符。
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

    /// 是不是 IP 字面值（IPv4 或 IPv6）。
    ///
    /// 站點比較要特別對待它：`127.0.0.1` 與 `0.0.1` 的後綴關係是巧合，
    /// 不是同一個站。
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

/// 「第三方」的判定規則。
///
/// **已知限制（故意不假裝更高明）**：沒有 Public Suffix List，所以用「後綴相等」
/// 近似同站。後果：
///
/// - `example.co.uk` 與 `co.uk` 會被當成同一個站（**低估**第三方）。
/// - `a.example.com` 與 `example.com` 是同一個站（正確）。
/// - `notexample.com` 與 `example.com` 是不同站（正確，而且這是最容易寫錯的一條）。
///
/// 低估而不是高估是刻意的：把第一方資源誤標成第三方，會令「第三方佔比」
/// 虛高，那個數字看起來很嚇人但沒有意義。要真正正確需要 PSL，那是 M4
/// 或引入一條資料檔時的事；現在把限制寫在程式碼裡，比在報告裡寫一句
/// 「可能有誤」有用。
public enum SiteRelation {

    public static func isSameSite(firstParty: String, request: String) -> Bool {
        let base = URLSanitizer.host(firstParty)
        let target = URLSanitizer.host(request)
        // 沒有第一方資訊（頂層文件自己、service worker、prefetch）→ 當第一方。
        // 反過來（request 解析不到主機）也一樣：拿不到證據就不指控。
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
