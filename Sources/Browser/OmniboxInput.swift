import Foundation

/// 網址欄輸入的解析：`example.com` 補成 https，`hello` 當搜尋字。
public enum OmniboxInput: Equatable {

    public enum Result: Equatable {
        case url(URL)
        case search(String)
    }

    private static let defaultScheme = "https"

    private static let searchBase = "https://duckduckgo.com/?q="

    /// 只有帶 `://` 的才算 scheme；寫成 `^[a-z]+:` 會把 `localhost:8080` 誤認成 scheme。
    private static let schemedPattern = #"^[a-zA-Z][a-zA-Z0-9+.\-]*://"#

    /// 合法的無斜線 scheme 白名單，其他 `foo:bar` 不當成 scheme。
    private static let slashlessSchemes = ["about:", "file:", "data:", "mailto:", "view-source:"]

    public static func parse(_ raw: String) -> Result? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.range(of: schemedPattern, options: .regularExpression) != nil {
            return URL(string: trimmed).map(Result.url)
        }

        let lowered = trimmed.lowercased()
        if slashlessSchemes.contains(where: { lowered.hasPrefix($0) }) {
            return URL(string: trimmed).map(Result.url)
        }

        // localhost（含 port）用 http，不補 https。
        if trimmed == "localhost" || trimmed.hasPrefix("localhost:") {
            return URL(string: "http://\(trimmed)").map(Result.url)
        }

        // 有空白，或者完全沒有點 → 當搜尋字。
        if trimmed.contains(" ") || !trimmed.contains(".") {
            return .search(trimmed)
        }

        return URL(string: "\(defaultScheme)://\(trimmed)").map(Result.url)
    }

    /// 搜尋字會展開成搜尋網址。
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
