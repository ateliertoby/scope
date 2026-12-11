import AppKit
import Browser

/// 所有瀏覽視窗的擁有者。`NSWindow` **不持有**它的 window controller，沒有人長期持有的話視窗會閃一下就消失。
///
/// - **primary**：唯一讀寫 `session.db` 的視窗。
/// - **secondary**：**不碰 `session.db`**（schema 沒有視窗這一維，會互相覆蓋），退出時寫進 `windows.json`。
@MainActor
final class WindowManager {

    static let shared = WindowManager()

    private var controllers: [BrowserWindowController] = []
    private weak var primary: BrowserWindowController?
    /// 最近一次由 bridge 停靠的視窗。
    private weak var docked: BrowserWindowController?
    private var observers: [ObjectIdentifier: NSObjectProtocol] = [:]

    private(set) var lastUserInteraction: Date = .distantPast
    private var interactionMonitor: Any?
    /// 再來一次會開出兩個新實例。
    private var isRelaunching = false

    /// 產品只用 `shared`；測試自己建一個。
    init() {}

    // MARK: - 註冊

    func registerPrimary(_ controller: BrowserWindowController) {
        primary = controller
        controllers.append(controller)
    }

    var primaryController: BrowserWindowController? { primary }

    /// 選單／服務動作的目標：**key window 優先**，否則 primary。
    var frontController: BrowserWindowController? {
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController {
            return key
        }
        return primary
    }

    /// Agent bridge 的預設視窗：key window → 最近停靠的視窗 → primary。
    /// 與 `frontController` 分開：停靠不搶焦點，Scope 可能沒有 key window，但人類的動作不應該改去停靠的視窗。
    var agentController: BrowserWindowController? {
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController {
            return key
        }
        if let docked, docked.window?.isVisible == true { return docked }
        return primary
    }

    /// 分頁 ID 全域唯一，不論哪個視窗在前面都要找得到。
    func agentContext(forTab id: UUID) -> AgentContextProvider? {
        controllers.first { $0.agentContext.store.tab(id: id) != nil }?.agentContext
    }

    /// 配額是全 app 的，不是逐視窗。
    var autopilotTabCount: Int {
        controllers.reduce(0) { $0 + $1.agentContext.store.tabs.filter { $0.control.isAgentControlled }.count }
    }

    /// 所有**可見**視窗的 frame（螢幕座標）。只算來源視窗的話，拖到另一個視窗會被當成拖出。
    var windowFrames: [CGRect] {
        controllers.compactMap { $0.window }.filter(\.isVisible).map(\.frame)
    }

    var windowCount: Int {
        controllers.filter { $0.window?.isVisible == true }.count
    }

    // MARK: - 新視窗

    /// 開一個 secondary 視窗，載入 `url`，放在 `point` 附近。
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

    /// ⌘N。沒有可見視窗時改為叫回 primary，因為只有它會寫會話。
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

    // MARK: - 停靠

    /// 把 Scope 放在錨點視窗旁邊。全螢幕或沒有螢幕可用時回 nil。
    /// `willOpenTab`：呼叫者會開自己的分頁，所以不先開空白分頁，`viewport` 也只決定寬度。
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
            // 沒有錨點：靠螢幕邊，不算 overlapped。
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

    /// 置中，再夾進螢幕的可視範圍。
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

    /// secondary 關掉之後要放掉 controller，否則會留下看不見但活著的 renderer。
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

    /// primary 寫 `session.db`，各視窗的 frame 與 secondary 的分頁寫 `windows.json`。
    func prepareForTermination() {
        primary?.prepareForTermination()
        saveWindowSession()
    }

    var hasVisibleWindow: Bool { windowCount > 0 }

    func showPrimary() {
        guard let primary else { return }
        primary.ensureVisible()
    }
}

// MARK: - 多視窗恢復

extension WindowManager {

    func windowSessionSnapshot() -> WindowSessionSnapshot {
        // 全螢幕的 frame 不是使用者擺的大小，不記。
        let primaryFrame = primary.flatMap { controller in
            controller.window?.styleMask.contains(.fullScreen) == true ? nil : controller.restorableFrame
        }
        // 不看 `isVisible`：縮到 Dock 或隱藏時也是 false。真正關掉的已由 `observeClose` 移除。
        let secondaries = controllers.filter { $0 !== primary }.compactMap { controller in
            controller.restorableFrame.map {
                SecondaryWindowSnapshot(frame: WindowFrameSnapshot($0), session: controller.sessionSnapshot())
            }
        }
        return WindowSessionSnapshot(primaryFrame: primaryFrame.map { WindowFrameSnapshot($0) },
                                     secondaryWindows: secondaries.filter { !$0.tabs.isEmpty })
    }

    func saveWindowSession(to store: WindowSessionStore? = BrowserWindowController.windowSessionStore) {
        guard let store else { return }
        do {
            try store.save(windowSessionSnapshot())
        } catch {
            NSLog("[scope] 視窗清單寫入失敗（%@）：%@", store.url.path, String(describing: error))
        }
    }

    /// 開回上一次的 secondary 視窗，並還原 primary 的位置。`background`：不搶鍵盤焦點。
    func restoreSecondaryWindows(background: Bool,
                                 from store: WindowSessionStore? = BrowserWindowController.windowSessionStore) {
        guard let snapshot = store?.load() else { return }
        let screens = NSScreen.screens.map(\.visibleFrame)
        if let window = primary?.window, let frame = snapshot.primaryFrame?.clamped(to: screens) {
            window.setFrame(frame, display: true)
        }
        let restored = snapshot.secondaryWindows.prefix(WindowSessionSnapshot.maxSecondaryWindows)
            .compactMap { makeRestoredWindow($0, visibleFrames: screens) }
        guard !restored.isEmpty else { return }
        NSLog("[scope] 恢復 %d 個額外視窗", restored.count)
        for controller in restored {
            if background {
                controller.window?.orderFrontRegardless()
            } else {
                controller.window?.makeKeyAndOrderFront(nil)
            }
        }
        // 最後一個開的會變成 key，要還給主視窗。
        if !background { primary?.window?.makeKeyAndOrderFront(nil) }
    }

    /// 建好但未顯示。沒有恢復得回來的分頁時回 nil。
    func makeRestoredWindow(_ snapshot: SecondaryWindowSnapshot,
                            visibleFrames: [CGRect]) -> BrowserWindowController? {
        let plan = snapshot.restorePlan
        guard !plan.isEmpty else { return nil }
        let controller = BrowserWindowController(mode: .secondary)
        controllers.append(controller)
        observeClose(of: controller)
        // 先定 frame 才載入，頁面第一次排版就用對的寬度。
        if let frame = snapshot.frame.clamped(to: visibleFrames) {
            controller.window?.setFrame(frame, display: false)
        }
        controller.restoreTabs(plan)
        return controller
    }
}

// MARK: - 自我重啟

extension WindowManager {

    /// 等舊進程消失才開新的，否則兩個實例會搶 CEF 的 profile 鎖與 bridge 的 port。
    /// **路徑只用位置參數傳**（`$1` = pid、`$2` = .app 路徑），不可以拼進這個字串。
    private static let waitForExit =
        "i=0; while kill -0 \"$1\" 2>/dev/null && [ \"$i\" -lt 100 ]; do sleep 0.1; i=$((i+1)); done; "

    static func relaunchArguments(pid: Int32, appPath: String, activate: Bool) -> [String] {
        let open = activate
            ? "exec /usr/bin/open -n \"$2\""
            : "exec /usr/bin/open -g -n \"$2\" --args --background"
        return ["-c", waitForExit + open, "scope-relaunch", String(pid), appPath]
    }

    /// 只看不改，事件原樣返回。
    func startTrackingUserInteraction() {
        guard interactionMonitor == nil else { return }
        interactionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.noteUserInteraction() }
            return event
        }
    }

    /// 也由 `ScopeApplication.sendEvent` 呼叫：它吃掉的事件，監聽器不保證見得到。
    func noteUserInteraction() {
        lastUserInteraction = Date()
    }

    func relaunchStatus() -> RelaunchStatus {
        RelaunchStatus(
            // 單元測試沒有建立 NSApplication。
            isAppActive: NSApp?.isActive ?? false,
            secondsSinceLastUserInteraction: lastUserInteraction == .distantPast
                ? .infinity : max(0, Date().timeIntervalSince(lastUserInteraction)),
            hasOpenJSDialog: controllers.contains(where: \.hasOpenJSDialog),
            hasActiveDownload: controllers.contains(where: \.hasActiveDownload))
    }

    /// 忙碌時 409，否則重啟。
    func requestRelaunch(_ request: BridgeRelaunchRequest) -> Result<BridgeRelaunchPayload, BridgeActionError> {
        switch RelaunchGuard.evaluate(relaunchStatus(), idleThreshold: request.idleSeconds, force: request.force) {
        case .busy(let reason):
            return .failure(BridgeActionError(status: 409, message: reason))
        case .allow:
            return performRelaunch(activate: request.activate)
        }
    }

    func performRelaunch(activate: Bool, appPath: String = Bundle.main.bundlePath)
        -> Result<BridgeRelaunchPayload, BridgeActionError> {
        guard appPath.hasSuffix(".app"), FileManager.default.fileExists(atPath: appPath) else {
            return .failure(BridgeActionError(status: 503, message: "not running from a .app bundle"))
        }
        guard !isRelaunching else {
            return .failure(BridgeActionError(status: 409, message: "relaunch already in progress"))
        }
        isRelaunching = true
        prepareForTermination()

        let pid = ProcessInfo.processInfo.processIdentifier
        // 等 HTTP 回應送完。用 `RunLoop.main` 的 `Timer`：CEF 的訊息泵不保證抽 `DispatchQueue.main`。
        let timer = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = Self.relaunchArguments(pid: pid, appPath: appPath, activate: activate)
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    // 沒有人會把我們開回來，所以不可以退出。
                    NSLog("[scope] 重啟失敗，繼續執行：%@", String(describing: error))
                    self?.isRelaunching = false
                    return
                }
                NSApp.terminate(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .common)

        let secondaries = controllers.filter { $0 !== primary && $0.tabCount > 0 }
        return .success(BridgeRelaunchPayload(
            pid: pid,
            buildId: AgentBridgeServer.buildID,
            windowCount: secondaries.count + (primary == nil ? 0 : 1),
            tabCount: secondaries.reduce(primary?.tabCount ?? 0) { $0 + $1.tabCount }))
    }
}
