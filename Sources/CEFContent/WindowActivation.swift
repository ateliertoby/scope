import AppKit

/// 把視窗變成 key window 並等到它真的是。
/// 由 shell 背景啟動時視窗不一定是 key，合成的鍵盤與點擊事件就到不了頁面。
@MainActor
public enum WindowActivation {

    /// 等到 `window.isKeyWindow` 為真才呼叫 `then`；等不到也會呼叫，讓後面的斷言自己失敗。
    public static func ensureKey(_ window: NSWindow,
                                 attemptsLeft: Int = 25,
                                 then: @escaping @MainActor () -> Void) {
        if window.isKeyWindow {
            then()
            return
        }
        if attemptsLeft <= 0 {
            print("  [state] 視窗一直不是 key（isVisible=\(window.isVisible)"
                  + " appActive=\(NSApp.isActive)）")
            then()
            return
        }
        // 兩層都要：`NSApp.activate` 不保證把視窗一齊帶到前面。
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                ensureKey(window, attemptsLeft: attemptsLeft - 1, then: then)
            }
        }
    }
}
