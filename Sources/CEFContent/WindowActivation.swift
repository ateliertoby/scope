import AppKit

/// 把視窗變成 key window，並**等到它真的是**。
///
/// 為甚麼需要一個共用的工具：所有「用合成事件驗輸入」的診斷都假設
/// 視窗是 key。那不是自動成立的事 —— 由 shell 背景啟動的行程，
/// `open -a` 有時回 `-600`（procNotFound）、`NSApp.activate` 有時只把 app
/// 帶到前面而視窗仍然不是 key。結果是一整批診斷同時紅，而產品其實是對的：
/// 實測 `window.isKeyWindow = false`、firstResponder 是 `NSWindow`，
/// 於是 ⌘T 沒有 target、點擊只被當成「把視窗帶到前面」。
///
/// 這種紅最危險：它看起來像「鍵盤／輸入功能壞了」，會令人去改一個
/// 沒有壞的地方。所以把啟動流程寫成一次、到處共用。
@MainActor
public enum WindowActivation {

    /// 等到 `window.isKeyWindow` 為真才呼叫 `then`。
    ///
    /// 等不到也會呼叫 `then`（並印一行狀態）—— 讓後面的斷言自己紅，
    /// 而不是靜靜卡住或靜靜通過。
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
        // 兩層都要：`NSApp.activate` 把 app 帶到前面，
        // `NSRunningApplication.activate` 連視窗一齊帶上來。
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
