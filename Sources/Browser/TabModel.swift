import Content
import Foundation
import Observation

/// 誰在駕駛這個分頁。
///
/// - `manual`：人類駕駛。Agent 只可以讀，任何寫操作一律 `409`。
/// - `autopilot`：Co-Pilot，Agent 駕駛。人類一碰內容區或按 `Esc` 即刻切回 `manual`。
/// - `fsd`：Full Self-Driving。誤觸會被吃掉，要連按兩下 `Esc` 或工具列按鈕才接管。
///   **只限** Agent 開的分頁（`TabOrigin.allows`）。
public enum TabControl: String, Sendable, Codable, Equatable {
    case manual
    case autopilot
    case fsd

    public var isAgentControlled: Bool { self != .manual }
}

/// 分頁由誰開的。**建立後不變**：Takeover 只改 `control`，`DELETE /tabs/:id` 要同時看兩者。
public enum TabOrigin: String, Sendable, Codable, Equatable {
    case user
    case agent

    /// 人類開的分頁不可以進入 `fsd`，否則會失去「一碰就接管」。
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

    /// 只應經 `TabStore.setControl` 改（它負責通知分頁列與工具列重畫）。
    public internal(set) var control: TabControl

    public let origin: TabOrigin

    /// 住在分頁而不是 surface 上：休眠會換掉 surface，醒來之後由這裡再套用。
    public var viewport: ViewportProfile

    /// 這個分頁自己的頁內搜尋狀態；find bar 只顯示目前分頁的。
    public var find = FindState()

    /// `nil` = 沒有休眠。與 `surface` 一起由 `TabStore.hibernate` 設定、由 `wake` 清掉。
    public var hibernated: HibernatedState?

    /// 內容層。只應由 `TabStore` 更換（`replaceSurface`／`hibernate`／`wake`）：要同時接上 delegate、關掉舊引擎。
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
