import Foundation

/// 網址欄輸入的解析。
///
/// 這是 M1 唯一有實質邏輯的 UI 部分，所以抽成純函數：`example.com` 要變成
/// `https://example.com`，而 `hello` 不應該變成 `https://hello`（那是一個
/// 一定失敗的網址）。這種判斷留在 UI 層就只能靠手試。
public enum OmniboxInput: Equatable {

    public enum Result: Equatable {
        case url(URL)
        case search(String)
    }

    /// 沒有 scheme、但有主機名的字串，預設用 https。
    ///
    /// 不用 http：現代網站九成支援 https，而 `http://` 會被 HSTS 升級或
    /// 直接失敗。真的需要 http 的人會自己打 scheme。
    private static let defaultScheme = "https"

    /// 搜尋引擎。選 DuckDuckGo 而不是 Google：不跟蹤使用者，而且不需要 API key。
    private static let searchBase = "https://duckduckgo.com/?q="

    /// 只有帶 `://` 的才算 scheme。
    ///
    /// **不可以寫成 `^[a-z]+:`**：`localhost:8080` 會被當成 scheme `localhost`，
    /// 於是得到一個 scheme 叫 localhost 的怪 URL（實測：測試立刻紅）。
    /// 主機名後面接 port 是最常見的輸入之一，一定要行得通。
    private static let schemedPattern = #"^[a-zA-Z][a-zA-Z0-9+.\-]*://"#

    /// 少數合法的無斜線 scheme。
    ///
    /// 這一份清單是白名單，不是「所有看起來像 scheme 的東西」——
    /// 寧可漏（`foo:bar` 會變成搜尋），也不要把 `host:port` 誤判成 scheme。
    private static let slashlessSchemes = ["about:", "file:", "data:", "mailto:", "view-source:"]

    public static func parse(_ raw: String) -> Result? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. 帶 `://` → 原樣用。
        if trimmed.range(of: schemedPattern, options: .regularExpression) != nil {
            return URL(string: trimmed).map(Result.url)
        }

        // 2. 白名單裡的無斜線 scheme → 原樣用。
        let lowered = trimmed.lowercased()
        if slashlessSchemes.contains(where: { lowered.hasPrefix($0) }) {
            return URL(string: trimmed).map(Result.url)
        }

        // 3. localhost（或 localhost:port）是開發時最常打的東西，而且一定要 http。
        //    放在 scheme 判斷之後：它本身不含 `://`，不會被誤認。
        if trimmed == "localhost" || trimmed.hasPrefix("localhost:") {
            return URL(string: "http://\(trimmed)").map(Result.url)
        }

        // 3. 有空白，或者完全沒有點 → 當搜尋字。
        //
        // 「沒有點」這一條很重要：`hello` 不是主機名，`https://hello` 一定失敗。
        // 使用者打一個字按 Enter，期望的是搜尋，不是錯誤頁。
        if trimmed.contains(" ") || !trimmed.contains(".") {
            return .search(trimmed)
        }

        // 4. 看起來像主機名（有點、沒有空白）→ 補 https。
        return URL(string: "\(defaultScheme)://\(trimmed)").map(Result.url)
    }

    /// 便利版本：搜尋字會展開成搜尋網址。
    public static func url(for raw: String) -> URL? {
        switch parse(raw) {
        case .url(let url):
            return url
        case .search(let query):
            let encoded = query.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed
            ) ?? query
            return URL(string: searchBase + encoded)
        case nil:
            return nil
        }
    }
}
