import AppKit
import Browser

/// 所有瀏覽視窗的擁有者。
///
/// 為甚麼需要它：到 C5 為止整個 app 只有一個視窗，`AppDelegate` 拿一個
/// `BrowserWindowController` 就夠了。C6 的「tab 拖出成新視窗」令「有幾個
/// 視窗」變成執行期的問題，而 `NSWindow` **不持有**它的 window controller
/// （`window.windowController` 是 unowned 語義）—— 只把 controller 放在
/// 區域變數裡，視窗一顯示 controller 就被釋放，症狀是「新視窗閃一下就消失」。
/// 所以一定要有人長期持有它們。
///
/// 兩個角色不可以混淆：
/// - **primary**：負責會話持久化（讀寫 `session.db`）。只有它一條。
/// - **secondary**：拖出來的新視窗，**不碰會話資料庫**。
///
/// 為甚麼 secondary 不寫會話：C4 的 schema 沒有「視窗」這一維（一張
/// `session_tabs` 表，`is_active` 只有一個）。兩個視窗都寫的話，最後寫的
/// 那個會把另一個的分頁清單蓋掉 —— 使用者下次啟動會少一批分頁，而且
/// 完全看不出原因。多視窗的會話要加 `window_id` 欄，那是 M1.5 之後的事。
@MainActor
final class WindowManager {

    static let shared = WindowManager()

    private var controllers: [BrowserWindowController] = []
    private weak var primary: BrowserWindowController?
    /// 最近一次由 bridge 停靠的視窗（M6 M2）。
    private weak var docked: BrowserWindowController?
    private var observers: [ObjectIdentifier: NSObjectProtocol] = [:]

    private init() {}

    // MARK: - 註冊

    func registerPrimary(_ controller: BrowserWindowController) {
        primary = controller
        controllers.append(controller)
    }

    var primaryController: BrowserWindowController? { primary }

    /// 選單／服務動作應該作用在哪一個視窗：**key window 優先**，否則 primary。
    ///
    /// 為甚麼不是直接用 primary：C6 之後可以有幾個視窗，而「用 Scope 開啟」
    /// 是使用者對著某個視窗按的 —— 把分頁開在另一個視窗（甚至在它後面）
    /// 會令使用者以為沒有反應。沒有 key window 時（視窗被關掉、或動作來自
    /// 服務而不是點擊）才退回 primary。
    var frontController: BrowserWindowController? {
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController {
            return key
        }
        return primary
    }

    /// Agent bridge 預設對著哪一個視窗：key window → 最近停靠的側邊視窗 → primary。
    ///
    /// 與 `frontController` 分開：停靠刻意不搶焦點，所以終端機在前景時 Scope
    /// 沒有 key window，Agent 緊接著的 `open` 應該落在剛停靠的那一個；
    /// 但服務選單（人類的動作）不應該因此改去側邊視窗。
    var agentController: BrowserWindowController? {
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController {
            return key
        }
        if let docked, docked.window?.isVisible == true { return docked }
        return primary
    }

    /// 擁有這個分頁的視窗的語境。分頁 ID 是全域唯一的，Agent 拿著 ID 就應該
    /// 找得到，不論現在哪個視窗在前面。
    func agentContext(forTab id: UUID) -> AgentContextProvider? {
        controllers.first { $0.agentContext.store.tab(id: id) != nil }?.agentContext
    }

    /// 所有視窗加起來由 Agent 駕駛（Co-Pilot + FSD）的分頁數（配額是全 app 的，不是逐視窗）。
    var autopilotTabCount: Int {
        controllers.reduce(0) { $0 + $1.agentContext.store.tabs.filter { $0.control.isAgentControlled }.count }
    }

    /// 所有**可見**視窗的 frame（螢幕座標）。
    ///
    /// 要包含所有視窗，不是只有來源那一個：否則「由 A 視窗拖到 B 視窗」
    /// 會被當成「拖到沒有東西的地方」，於是開出第三個視窗。
    var windowFrames: [CGRect] {
        controllers.compactMap { $0.window }.filter(\.isVisible).map(\.frame)
    }

    var windowCount: Int {
        controllers.filter { $0.window?.isVisible == true }.count
    }

    // MARK: - 新視窗

    /// 開一個**不是** primary 的視窗，載入 `url`，放在 `point` 附近。
    @discardableResult
    func openInNewWindow(url: URL, near point: NSPoint?) -> BrowserWindowController {
        let controller = BrowserWindowController(mode: .secondary)
        controllers.append(controller)
        observeClose(of: controller)
        controller.showWindow(nil)
        if let point {
            place(controller.window, near: point)
        }
        controller.openNewTab(url: url)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    /// ⌘N：開一個 secondary 視窗，附一個空白分頁。
    ///
    /// 一個可見視窗都沒有時（最後一個分頁／視窗被關掉），改為把 primary
    /// 弄回來 —— primary 的 controller 一直活著，而且只有它會寫會話；
    /// 這時再多開一個 secondary 會令會話的主人永遠留在幕後。
    func openNewWindow() {
        guard hasVisibleWindow else {
            showPrimary()
            return
        }
        let controller = BrowserWindowController(mode: .secondary)
        controllers.append(controller)
        observeClose(of: controller)
        controller.showWindow(nil)
        controller.openNewTab()
        controller.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - 停靠（M6 M2）

    /// 把 Scope 放在錨點視窗（終端機／IDE）旁邊。全螢幕或沒有螢幕可用時回 nil。
    ///
    /// `willOpenTab`：呼叫者緊接著會在這個視窗開自己的分頁。這時新視窗不先開
    /// 空白分頁，`viewport` 也只決定寬度 —— 不可以改到使用者正在看的那一頁。
    func dockWindow(anchorPID: pid_t?, anchorBundleID: String? = nil, side: DockSide, width: CGFloat?,
                    viewport: ViewportProfile?, newWindow: Bool, activate: Bool,
                    willOpenTab: Bool = false)
        -> (controller: BrowserWindowController, placement: DockPlacement)? {
        let controller: BrowserWindowController
        if newWindow {
            controller = BrowserWindowController(mode: .secondary)
            controllers.append(controller)
            observeClose(of: controller)
            controller.showWindow(nil)
            if !willOpenTab { controller.openNewTab() }
        } else {
            guard let existing = agentController ?? primaryController else { return nil }
            // 全螢幕的尺寸由系統管，搬不動。
            guard existing.window?.styleMask.contains(.fullScreen) != true else { return nil }
            controller = existing
            if controller.window?.isVisible != true { controller.ensureVisible() }
        }
        guard let window = controller.window else { return nil }

        let preferredWidth: CGFloat
        if let width {
            preferredWidth = width
        } else if let viewport, !viewport.isDesktop {
            preferredWidth = CGFloat(viewport.effectiveWidth)
        } else {
            preferredWidth = max(min(window.frame.width, 720), 420)
        }

        let placement: DockPlacement
        if let anchor = WindowDocking.anchorFrame(forPID: anchorPID, bundleID: anchorBundleID) {
            placement = WindowDockPlanner.plan(anchor: anchor.frame, visibleScreen: anchor.screen.visibleFrame,
                                               preferredWidth: preferredWidth, side: side)
        } else if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            // 沒有錨點：靠螢幕邊。沒有東西可以被蓋住，所以不算 overlapped。
            let edge = WindowDockPlanner.plan(anchor: visible, visibleScreen: visible,
                                              preferredWidth: preferredWidth, side: side)
            placement = DockPlacement(frame: edge.frame, side: edge.side, overlapped: false)
        } else {
            return nil
        }

        controller.prepareForDocking(viewport: viewport)
        if let viewport, !willOpenTab { controller.applyViewportToActiveTab(viewport) }
        window.setFrame(placement.frame, display: true)
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            // 不搶終端機的鍵盤。
            window.orderFrontRegardless()
        }
        docked = controller
        return (controller, placement)
    }

    /// 把視窗放在放手的位置附近（置中，再夾進螢幕的可視範圍）。
    private func place(_ window: NSWindow?, near point: NSPoint) {
        guard let window else { return }
        let size = window.frame.size
        var origin = NSPoint(x: point.x - size.width / 2, y: point.y - size.height / 2)
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX), max(visible.maxX - size.width, visible.minX))
            origin.y = min(max(origin.y, visible.minY), max(visible.maxY - size.height, visible.minY))
        }
        window.setFrameOrigin(origin)
    }

    /// secondary 視窗關掉之後就放掉 controller —— 否則拖幾次就留下幾個
    /// 看不見但活著的視窗（連同它們的 renderer 與觀測取樣）。
    private func observeClose(of controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        let key = ObjectIdentifier(controller)
        observers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.controllers.removeAll { $0 === controller }
                if let observer = self.observers.removeValue(forKey: key) {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }
    }

    // MARK: - 生命週期

    /// ⌘Q 之前寫最後一次會話。**只有 primary** 有東西要寫。
    func prepareForTermination() {
        primary?.prepareForTermination()
    }

    /// Dock 圖示被按（或 reopen）時：主視窗不見了就弄回來。
    ///
    /// 主視窗可能在「把最後一個分頁拖出去」時被關掉（那時 primary 的
    /// controller 仍然活著，只是沒有視窗），所以要開一個新分頁再顯示。
    var hasVisibleWindow: Bool { windowCount > 0 }

    func showPrimary() {
        guard let primary else { return }
        primary.ensureVisible()
    }
}
