import Foundation

public enum ShareItem: Equatable, Sendable {
    case url(URL)
    case text(String)
}

/// 決定分享面板的 items。`NSSharingServicePicker` 由 items 的形狀推導可用服務。
public enum SharePayload {

    /// 與開啟外部網址共用同一條白名單（`OpenURLPolicy`）。
    public static func canShare(url: URL?) -> Bool {
        guard let url else { return false }
        return OpenURLPolicy.accepts(url)
    }

    /// 網址一定在；標題只有非空、而且與網址不同時才加（空字串會令 picker 出現空白項目）。
    public static func items(url: URL, title: String) -> [ShareItem] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != url.absoluteString else {
            return [.url(url)]
        }
        return [.url(url), .text(trimmed)]
    }
}
