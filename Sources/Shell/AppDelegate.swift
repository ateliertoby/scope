import AppKit
import Browser
import CEFContent
import Content

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var windowController: BrowserWindowController?

    /// M4 M2：本機 Agent bridge（`127.0.0.1:19222`）。啟動失敗不影響 app。
    private var agentBridge: AgentBridgeServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = BrowserWindowController(mode: .primary)
        WindowManager.shared.registerPrimary(controller)
        controller.showWindow(nil)
        windowController = controller

        // 從 shell 的 `open` 啟動時，macOS 不一定會把 app 帶到前景，視窗就開在
        // 別的視窗後面 —— 開發期非常容易被誤判成「app 冇開到」。所以開發版強制拉前；
        // 但若由 `scope-ctx` 自動冷啟動（`--background`），刻意不搶終端機鍵盤焦點。
        let background = CommandLine.arguments.contains("--background")
        #if DEBUG
        if !background {
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.orderFrontRegardless()
        }
        #endif

        // 里程碑量測點：`showWindow` 之後 window 已經在畫面上（不一定已繪製完，
        // 但這正是「使用者見到視窗」的時刻）。首頁載入完成由 `CEFSurface` 標記。
        StartupTrace.mark(.windowVisible)

        WindowManager.shared.startTrackingUserInteraction()
        // 排在 bridge 之前：`/health` 答得到的時候，所有視窗都已經開回來。
        WindowManager.shared.restoreSecondaryWindows(background: background)

        // 永遠問「現在前面那個視窗」：Agent 要的是使用者眼前的分頁。
        let bridge = AgentBridgeServer(config: .resolve()) {
            WindowManager.shared.agentController?.agentContext
        }
        bridge.start()
        agentBridge = bridge
    }

    /// 系統要我們開啟一些網址或檔案：`open -a Scope <url>`、雙擊 `.html`、
    /// 其他 app 的「用 Scope 開啟」。**這是唯一一條入口。**
    ///
    /// 為甚麼不是 `NSAppleEventManager` 的 `GURL`：第一版兩條都寫了（計劃
    /// 也是這樣寫），但量到 GURL handler 一次都沒有被呼叫（計數 = 0，而
    /// 分頁照樣開對）。`open -a` 送的是 LaunchServices 的「open URLs」事件，
    /// AppKit 直接轉成這個方法；`GURL` 是 URL scheme（`mailto:` 那類）走的
    /// 路，而我們沒有宣告任何自訂 scheme。
    ///
    /// 留著那條死路徑的代價不是幾行碼：它會令人以為「handler 壞了」是一個
    /// 可能的故障點，於是花時間查一個不存在的原因。
    ///
    /// 暖啟動時這個方法會在 app 已運行時被呼叫；冷啟動時它會在
    /// `applicationDidFinishLaunching` 之後約 34ms 才來（實測）—— 兩種都交給
    /// router，由 `OpenURLPolicy` 決定是換掉空白分頁還是開新分頁。
    func application(_ application: NSApplication, open urls: [URL]) {
        NSLog("[scope] 系統開啟 %d 個檔案／網址：%@",
              urls.count, urls.map(\.absoluteString).joined(separator: ", "))
        OpenURLRouter.shared.deliverFromSystem(urls)
    }

    /// 正常退出（⌘Q）之前把會話寫下來，並標記 `clean_exit = 1`。
    ///
    /// 用 `applicationWillTerminate` 而不是 `NSWindow.windowWillClose`：
    /// 關視窗不是退出（⌘W 關的是分頁），而這裡要的是「整個 app 要結束」。
    /// crash 不會走到這裡 —— 那正是「crash 之後仍然能恢復」的唯一證明方式：
    /// 資料必須在 crash **之前**就已經在磁碟上。
    func applicationWillTerminate(_ notification: Notification) {
        // 走 manager 而不是自己那一個：C6 之後可能有多個視窗。primary 寫
        // `session.db`，其餘視窗由 manager 寫進 `windows.json`。
        WindowManager.shared.prepareForTermination()
        agentBridge?.stop()
        agentBridge = nil
    }

    // MARK: - 服務（C7）

    /// 「服務」選單的收件人。`Info.plist` 的 `NSServices` → `NSMessage`
    /// 寫的是 `openURLFromService`，所以 selector 必須是
    /// `openURLFromService:userData:error:`（三段）。
    ///
    /// 為甚麼放在 `AppDelegate` 而不是某個 view：`pbs` 沿 responder chain
    /// 找實作，而 `NSApplication` 的搜尋範圍包含 delegate。放在 view 上的話，
    /// 只要 first responder 換成 `NSWindow`（關一個分頁就會），鏈就跳過它，
    /// 服務就變成「選單有、按了沒反應」。
    ///
    /// `error` 是 out 參數：回 `nil` 代表成功，回字串系統會顯示一個 alert。
    /// 靜靜失敗是我們最不想要的結果（使用者無法分辨「沒有反應」與「壞了」）。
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
        // 瀏覽器不應該因為關掉一個視窗就整個退出：⌘W 關的是分頁，不是 app。
        // 退出的唯一入口是 ⌘Q（→ `NSApp.terminate`）。
        return false
    }

    /// ⌘N。放在 app delegate 而不是 window controller：一個視窗都沒有時，
    /// responder chain 上就沒有 `BrowserWindowController`，但 `NSApp` 的
    /// delegate 一定在鏈的末端。
    @objc func newWindow(_ sender: Any?) {
        WindowManager.shared.openNewWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            // 主視窗可能被關掉了（把最後一個分頁拖出去時會關窗），
            // 所以要經 `ensureVisible()` 補一個分頁再顯示。
            WindowManager.shared.showPrimary()
        }
        return true
    }
}
