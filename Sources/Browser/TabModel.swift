import Content
import Foundation
import Observation

@Observable
@MainActor
public final class TabModel: Identifiable {

    public let id: UUID
    public var title: String
    public var url: URL
    public var isLoading: Bool

    /// 這個分頁自己的頁內搜尋狀態（⌘F）。
    ///
    /// 放在 tab 上而不是 find bar 上：find bar 只有一個，但它顯示的是
    /// **目前分頁**的狀態。狀態若住在 bar 上，切 tab 就會看到上一個 tab 的
    /// `3/17`，而且切回去也回不來。
    public var find = FindState()

    /// 內容層。**可換**：會話恢復時先給一個 `HibernatedSurface`（不佔 renderer），
    /// 分頁第一次被切到才換成真的引擎。
    ///
    /// setter 只開到 module 內部，而正常情況只有 `TabStore.replaceSurface` 會用：
    /// 換 surface 要同時接上 delegate 與通知畫布，那兩件事缺一件就會出現
    /// 「頁面活著但殼層不知道」的分頁。
    public internal(set) var surface: any ContentSurface

    public init(
        id: UUID = UUID(),
        url: URL,
        title: String = "",
        isLoading: Bool = false,
        surface: any ContentSurface
    ) {
        self.id = id
        self.url = url
        self.title = title.isEmpty ? Self.defaultTitle(for: url) : title
        self.isLoading = isLoading
        self.surface = surface
    }

    static func defaultTitle(for url: URL) -> String {
        url.host() ?? url.absoluteString
    }
}
