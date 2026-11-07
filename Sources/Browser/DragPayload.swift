import Foundation

/// 從別的 app 拖進來的一個東西（網址、檔案、或者純文字）。
///
/// **為甚麼要一個型別而不是直接讀 pasteboard**：讀 pasteboard 是 AppKit 的事
/// （Shell），「這堆字串代表要開啟甚麼」是決策（Browser）。分開之後，
/// 決策的每一條分支都可以在單元測試裡跑，不需要真的有人拖東西。
///
/// 這一層只回答一個問題：**這次拖放最多要開啟哪一個網址**。
/// 它不回答「開新分頁還是導航目前分頁」—— 那是放置位置（分頁列／頁面）
/// 的事，由 AppKit 決定誰收到 drop，不是我們猜。
public struct DroppedPayload: Equatable, Sendable {

    /// `public.url`。Safari／Chrome 拖連結、拖圖片是這個。
    public var url: URL?

    /// `public.file-url`。Finder 拖檔案是這個。
    public var fileURL: URL?

    /// `public.utf8-plain-text`。拖一段選取文字時只有這個。
    public var text: String?

    public init(url: URL? = nil, fileURL: URL? = nil, text: String? = nil) {
        self.url = url
        self.fileURL = fileURL
        self.text = text
    }

    /// 這次拖放要開啟的網址。沒有就是 `nil`（＝拒絕這次拖放）。
    ///
    /// 三條規則，次序有意義：
    /// 1. **真 URL 優先**：一個連結同時帶 `public.url` 與 `public.utf8-plain-text`，
    ///    用文字那條會把 `?a=1&b=2` 之類的東西交給 URL 解析器再猜一次。
    /// 2. **檔案**：`file://` 也要過白名單。拖一個 `.app` 進來時 CEF 會拒絕，
    ///    但我們在這一層就擋，log 才說得出「為甚麼沒有反應」。
    /// 3. **純文字只有「本身就是網址」才算**：`OmniboxInput.parse` 回 `.search`
    ///    的一律拒絕。拖一段文字到分頁列就開一個搜尋頁，是那種「按了一次
    ///    就再也不敢拖」的行為。
    public func navigableURL() -> URL? {
        if let url, OpenURLPolicy.accepts(url) {
            return url
        }
        if let fileURL, fileURL.isFileURL, OpenURLPolicy.accepts(fileURL) {
            return fileURL
        }
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              case .url(let parsed)? = OmniboxInput.parse(trimmed),
              OpenURLPolicy.accepts(parsed)
        else { return nil }
        return parsed
    }
}
