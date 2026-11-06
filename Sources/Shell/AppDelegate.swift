import AppKit
import Browser
import CEFContent
import Content

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var windowController: BrowserWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = BrowserWindowController()
        controller.showWindow(nil)
        windowController = controller

        // 從 shell 的 `open` 啟動時，macOS 不一定會把 app 帶到前景，視窗就開在
        // 別的視窗後面 —— 開發期非常容易被誤判成「app 冇開到」。所以開發版強制拉前。
        #if DEBUG
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.orderFrontRegardless()
        #endif

        // 里程碑量測點：`showWindow` 之後 window 已經在畫面上（不一定已繪製完，
        // 但這正是「使用者見到視窗」的時刻）。首頁載入完成由 `CEFSurface` 標記。
        StartupTrace.mark(.windowVisible)
    }

    /// 正常退出（⌘Q）之前把會話寫下來，並標記 `clean_exit = 1`。
    ///
    /// 用 `applicationWillTerminate` 而不是 `NSWindow.windowWillClose`：
    /// 關視窗不是退出（⌘W 關的是分頁），而這裡要的是「整個 app 要結束」。
    /// crash 不會走到這裡 —— 那正是「crash 之後仍然能恢復」的唯一證明方式：
    /// 資料必須在 crash **之前**就已經在磁碟上。
    func applicationWillTerminate(_ notification: Notification) {
        windowController?.prepareForTermination()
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            windowController?.showWindow(nil)
        }
        return true
    }
}
