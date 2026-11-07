import Foundation

/// 系統送進來一個網址時，應該對分頁做甚麼。
///
/// 這一層刻意是**純值運算**：判斷「要不要重用那個空白分頁」不需要 CEF、
/// 不需要視窗，所以可以在單元測試裡把每一種組合都跑一次。
/// 真正動手的部分（建立 surface、載入）留在殼層。
public enum OpenURLDecision: Equatable {
    /// 目前只有一個未動過的空白分頁 → 把它換成這個網址，**不要**再開一個。
    ///
    /// 這是「冷啟動帶 URL 不會多一個空白分頁」的實作方式。使用者在 Finder
    /// 雙擊一個 .html、或者在別的 app 按「用 Scope 開啟」時，看到的就是
    /// 那一個網址，而不是「空白頁 + 網址頁」。
    case reuseOnlyTab(URL)

    /// 開一個新分頁。`foreground` 只有第一個是 true。
    case newTab(URL, foreground: Bool)

    /// 不處理（scheme 不在白名單、或者根本不是網址）。
    case ignore(URL)
}

/// 分頁的狀態，只取決策需要的部分。
public struct OpenURLTabState: Equatable {
    public let url: URL?
    public let isActive: Bool

    public init(url: URL?, isActive: Bool = false) {
        self.url = url
        self.isActive = isActive
    }
}

public enum OpenURLPolicy {

    /// 可以從外部交給瀏覽器的 scheme。
    ///
    /// 只收 `http`／`https`／`file`：
    /// - `javascript:` 由外部送進來等於「在目前頁面執行別人寫的腳本」，
    ///   這不是方便功能，是一個攻擊面。CEF 自己也會擋，但擋在我們這一層
    ///   才有 log 可以查。
    /// - `data:`／`blob:` 沒有「一個頁面」的概念，也沒有網址列可以顯示。
    /// - 其他 scheme（`mailto:`、`tel:`）應該由系統交給對應的 app，
    ///   搶過來只會令使用者按下 mailto 之後見到一個空白分頁。
    public static let acceptedSchemes: Set<String> = ["http", "https", "file"]

    public static func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        guard acceptedSchemes.contains(scheme) else { return false }
        // `file://` 沒有 host 也沒有 path 的話不是一個可開啟的檔案，
        // 而 CEF 拿到它會回一個沒有錯誤訊息的空白頁。
        if scheme == "file", url.path.isEmpty || url.path == "/" {
            return false
        }
        return true
    }

    /// 唯一的空白分頁才可以被換掉。
    ///
    /// 條件刻意收得很窄：**只有一個**分頁，而且它仍然是 `about:blank`。
    /// - 已經有兩個以上分頁（包括會話恢復出來的）→ 開新分頁，
    ///   否則使用者會在不知情的情況下失去正在看的那一頁。
    /// - 那一個分頁已經導航到別的地方 → 不可以覆蓋它。
    public static func canReuseOnlyTab(_ tabs: [OpenURLTabState]) -> Bool {
        guard tabs.count == 1 else { return false }
        return tabs[0].url?.absoluteString == "about:blank"
    }

    /// 一組網址 → 一組動作。次序保留，重複的網址只處理一次
    /// （Finder 對同一個檔案有時會送兩次，兩次就會開兩個一樣的分頁）。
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
