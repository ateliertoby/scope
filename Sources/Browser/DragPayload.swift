import Foundation

/// 從別的 app 拖進來的內容；只決定要開啟哪個網址，開在哪個分頁由 drop 的位置決定。
public struct DroppedPayload: Equatable, Sendable {

    /// `public.url`（拖連結、拖圖片）。
    public var url: URL?

    /// `public.file-url`（Finder 拖檔案）。
    public var fileURL: URL?

    /// `public.utf8-plain-text`（拖選取文字）。
    public var text: String?

    public init(url: URL? = nil, fileURL: URL? = nil, text: String? = nil) {
        self.url = url
        self.fileURL = fileURL
        self.text = text
    }

    /// 這次拖放要開啟的網址；`nil` 代表拒絕。次序：真 URL → 檔案 → 純文字，全部要過 `OpenURLPolicy`。
    /// 純文字只有本身就是網址才算（`.search` 一律拒絕）。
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
