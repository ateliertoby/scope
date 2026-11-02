import Foundation

/// 命令面板的「前往網址」候選。
///
/// 存在的理由：命令面板的輸入框如果打了網址卻**一條結果都沒有**，那個輸入框
/// 就是死路 —— 使用者只會覺得「面板壞了」。所以查詢可以被當成網址時，
/// 在最前面插一條「前往 …」，Enter 就導航。
///
/// ## 為什麼用 `parse` 而**不是** `OmniboxInput.url(for:)`
///
/// `url(for:)` 會把任何查詢都變成 DuckDuckGo 網址：打 `reload` 得到
/// `https://duckduckgo.com/?q=reload`。於是面板每一刻都有一條「前往 …」壓在
/// 最前面，而 Enter 永遠執行它 —— 命令面板就永遠選不到命令。
///
/// 網址欄需要那個行為（打了字按 Enter 要馬上去搜尋），命令面板不需要。
/// 同一個解析器，兩種用法，差別就在「搜尋字要不要算候選」。
public enum PaletteUrlCommand {

    public struct Target: Equatable, Sendable {
        public let url: URL
        /// 清單標題，例如「前往 example.com」。
        public let title: String
        /// 清單副標題：真正會載入的網址（`example.com` → `https://example.com`）。
        public let subtitle: String
    }

    /// 上限是為了不讓貼上一大段文字時多建一個 URL 物件；瀏覽器網址也不會這麼長。
    private static let maxLength = 2048

    /// 查詢字串可以當網址用就回傳候選，否則 `nil`。
    public static func target(for raw: String) -> Target? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLength else { return nil }
        guard let parsed = OmniboxInput.parse(trimmed), case .url(let url) = parsed else {
            return nil
        }
        return Target(url: url, title: "前往 \(trimmed)", subtitle: url.absoluteString)
    }
}
