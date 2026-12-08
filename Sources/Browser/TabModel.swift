import Content
import Foundation
import Observation

/// 誰在駕駛這個分頁（M5 M1）。
///
/// - `manual`：人類駕駛。Agent 只可以讀，任何寫操作一律 `409`。
/// - `autopilot`：Co-Pilot，Agent 駕駛。人類一碰內容區或按 `Esc` 即刻切回 `manual`。
/// - `fsd`：Full Self-Driving，Agent 跑自動測試／多步驟流程。人類在內容區的誤觸會被吃掉；
///   要連按兩下 `Esc` 或工具列按鈕才接管。**只限** Agent 開的分頁（`TabOrigin.allows`）。
public enum TabControl: String, Sendable, Codable, Equatable {
    case manual
    case autopilot
    case fsd

    /// Agent 正在駕駛（Co-Pilot 或 FSD）。
    public var isAgentControlled: Bool { self != .manual }
}

/// 分頁由誰開的（M5 M1）。**建立後不變**：人類 Takeover 只改 `control`，
/// 不會把 Agent 開的分頁變成人類的 —— `DELETE /tabs/:id` 要同時看兩者。
public enum TabOrigin: String, Sendable, Codable, Equatable {
    case user
    case agent

    /// 人類開的分頁不可以進入 `fsd`：那會令人類在自己的分頁上失去「一碰就接管」。
    public func allows(_ control: TabControl) -> Bool {
        control != .fsd || self == .agent
    }
}

@Observable
@MainActor
public final class TabModel: Identifiable {

    public let id: UUID
    public var title: String
    public var url: URL
    public var isLoading: Bool

    /// 駕駛權。只應經 `TabStore.setControl` 改（它負責通知分頁列與工具列重畫）。
    public internal(set) var control: TabControl

    /// 開啟來源。
    public let origin: TabOrigin

    /// 視口（M6 M1）。住在分頁而不是 surface 上：休眠會換掉 surface，
    /// 醒來之後要由這裡再套用一次。
    public var viewport: ViewportProfile

    /// 這個分頁自己的頁內搜尋狀態（⌘F）。
    ///
    /// 放在 tab 上而不是 find bar 上：find bar 只有一個，但它顯示的是
    /// **目前分頁**的狀態。狀態若住在 bar 上，切 tab 就會看到上一個 tab 的
    /// `3/17`，而且切回去也回不來。
    public var find = FindState()

    /// 休眠狀態。`nil` = 這個分頁現在有引擎（或者從來沒有休眠過）。
    ///
    /// **與 surface 分開存**：surface 是「畫面怎麼畫」，這個是「休眠這件事的
    /// 資料」。兩者由 `TabStore.hibernate` 一起設定、由 `wake` 一起清掉 ——
    /// 只設一邊的症狀是「畫面已經是引擎，但面板仍然寫休眠中」。
    public var hibernated: HibernatedState?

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
        hibernated: HibernatedState? = nil,
        control: TabControl = .manual,
        origin: TabOrigin = .user,
        viewport: ViewportProfile = .desktop,
        surface: any ContentSurface
    ) {
        self.id = id
        self.url = url
        self.title = title.isEmpty ? Self.defaultTitle(for: url) : title
        self.isLoading = isLoading
        self.hibernated = hibernated
        self.control = origin.allows(control) ? control : .manual
        self.origin = origin
        self.viewport = viewport
        self.surface = surface
    }

    static func defaultTitle(for url: URL) -> String {
        url.host() ?? url.absoluteString
    }
}
