import AppKit
import Browser
import CEFContent
import Content

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var windowController: BrowserWindowController?

    /// 啟動失敗不影響 app。
    private var agentBridge: AgentBridgeServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = BrowserWindowController(mode: .primary)
        WindowManager.shared.registerPrimary(controller)
        controller.showWindow(nil)
        windowController = controller

        // 由 shell `open` 啟動時 macOS 不一定把 app 帶到前景，開發版強制拉前；`--background` 不搶焦點。
        let background = CommandLine.arguments.contains("--background")
        #if DEBUG
        if !background {
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.orderFrontRegardless()
        }
        #endif

        StartupTrace.mark(.windowVisible)

        WindowManager.shared.startTrackingUserInteraction()
        // 排在 bridge 之前：`/health` 答得到時，所有視窗都已經開回來。
        WindowManager.shared.restoreSecondaryWindows(background: background)

        // 每次都問，不綁死視窗：Agent 要的是使用者眼前的分頁。
        let bridge = AgentBridgeServer(config: .resolve()) {
            WindowManager.shared.agentController?.agentContext
        }
        bridge.start()
        agentBridge = bridge
    }

    /// 系統開啟網址／檔案的唯一入口（`open -a` 也走這裡，不是 `GURL` Apple Event）。
    /// 冷啟動時在 `applicationDidFinishLaunching` 之後才來；換掉空白分頁還是開新分頁由 `OpenURLPolicy` 決定。
    func application(_ application: NSApplication, open urls: [URL]) {
        NSLog("[scope] 系統開啟 %d 個檔案／網址：%@",
              urls.count, urls.map(\.absoluteString).joined(separator: ", "))
        OpenURLRouter.shared.deliverFromSystem(urls)
    }

    /// 正常退出才會走到這裡（crash 不會），所以在此標記 `clean_exit = 1`。
    func applicationWillTerminate(_ notification: Notification) {
        // primary 寫 `session.db`，其餘視窗由 manager 寫進 `windows.json`。
        WindowManager.shared.prepareForTermination()
        agentBridge?.stop()
        agentBridge = nil
    }

    // MARK: - 服務

    /// `Info.plist` 的 `NSMessage` 是 `openURLFromService`，selector 必須是這三段。
    /// 放在 delegate 而不是 view：first responder 變成 `NSWindow` 時，responder chain 會跳過 contentView。
    /// `error` 設成字串時，系統會顯示 alert。
    @objc func openURLFromService(_ pasteboard: NSPasteboard,
                                  userData: String,
                                  error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let message = ServicesBridge.handle(pasteboard) {
            error.pointee = message as NSString
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if ProcessInfo.processInfo.environment["SCOPE_CEF_TRACE"] != nil {
            let windows = NSApp.windows.map {
                "\(type(of: $0)) visible=\($0.isVisible) released=\($0.isReleasedWhenClosed) title=\($0.title)"
            }
            NSLog("[scope] 最後一個視窗關閉？目前視窗：\n%@", windows.joined(separator: "\n"))
        }
        // ⌘W 關的是分頁，不是 app；退出只經 ⌘Q。
        return false
    }

    /// ⌘N。放在 app delegate：一個視窗都沒有時，responder chain 上沒有 `BrowserWindowController`。
    @objc func newWindow(_ sender: Any?) {
        WindowManager.shared.openNewWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            // 主視窗可能已被關掉，`showPrimary()` 會補一個分頁再顯示。
            WindowManager.shared.showPrimary()
        }
        return true
    }
}
