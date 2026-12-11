import Foundation

/// 系統送進來一個網址時，應該對分頁做甚麼。
public enum OpenURLDecision: Equatable {
    /// 把唯一、未動過的空白分頁換成這個網址，**不要**再開一個。
    case reuseOnlyTab(URL)

    /// 沒有重用分頁時，只有第一個的 `foreground` 是 true。
    case newTab(URL, foreground: Bool)

    /// scheme 不在白名單、或者不是可開啟的網址。
    case ignore(URL)
}

public struct OpenURLTabState: Equatable {
    public let url: URL?
    public let isActive: Bool

    public init(url: URL?, isActive: Bool = false) {
        self.url = url
        self.isActive = isActive
    }
}

public enum OpenURLPolicy {

    /// 可以從外部交給瀏覽器的 scheme。安全邊界：`javascript:` 由外部送進來等於在頁面執行別人的腳本。
    public static let acceptedSchemes: Set<String> = ["http", "https", "file"]

    public static func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        guard acceptedSchemes.contains(scheme) else { return false }
        // `file://` 沒有實際路徑時，CEF 只會回一個沒有錯誤訊息的空白頁。
        if scheme == "file", url.path.isEmpty || url.path == "/" {
            return false
        }
        return true
    }

    /// **只有一個**分頁、而且仍然是 `about:blank` 才可以換掉，避免覆蓋使用者正在看的頁面。
    public static func canReuseOnlyTab(_ tabs: [OpenURLTabState]) -> Bool {
        guard tabs.count == 1 else { return false }
        return tabs[0].url?.absoluteString == "about:blank"
    }

    /// 次序保留，重複的網址只處理一次（Finder 有時會把同一個檔案送兩次）。
    public static func decide(urls: [URL], tabs: [OpenURLTabState]) -> [OpenURLDecision] {
        var seen = Set<String>()
        var unique: [URL] = []
        for url in urls {
            let key = url.absoluteString
            guard seen.insert(key).inserted else { continue }
            unique.append(url)
        }

        var decisions: [OpenURLDecision] = []
        var reusable = canReuseOnlyTab(tabs)
        var alreadyFocused = false

        for url in unique {
            guard accepts(url) else {
                decisions.append(.ignore(url))
                continue
            }
            if reusable {
                reusable = false
                alreadyFocused = true
                decisions.append(.reuseOnlyTab(url))
            } else {
                decisions.append(.newTab(url, foreground: !alreadyFocused))
                alreadyFocused = true
            }
        }
        return decisions
    }
}
