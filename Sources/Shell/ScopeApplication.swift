import AppKit
import CEFContent

/// 應用程式物件。
///
/// 它繼承 `NSApplication` 的唯一理由是：CEF 需要在事件的派發過程中知道
/// 「現在是不是在 `sendEvent:` 裡面」。Chromium 的 macOS message pump 會
/// 用 `-isHandlingSendEvent` / `-setHandlingSendEvent:` 問這個問題
/// （C++ 側的 `CefScopedSendingEvent` 就是它的 RAII 包裝）。
///
/// 注意：**不需要** conform `CefAppProtocol`。M0 的註解本來寫要一條 `.mm`
/// category，M1 實測推翻：沒有任何 conformance，`CefInitialize` 一樣回 true，
/// 有差異的只是巢狀事件派發時的保護。所以兩個 selector 已經足夠。
final class ScopeApplication: NSApplication {

    /// 正在 `sendEvent:` 裡面。CEF 用這個避免在事件派發中途再跑一輪事件。
    private var handlingSendEvent = false

    /// 已經批准退出，下一次 `terminate` 直接走 `super`。
    private var terminationApproved = false

    /// 已經發出「等 browser 關完」的請求，避免重複掛 callback。
    private var waitingForBrowsers = false

    override func sendEvent(_ event: NSEvent) {
        // M5 M1：前景分頁由 Agent 駕駛時，人類一碰內容區／按 Esc 即刻 Takeover。
        // 放在最前：Esc 是緊急煞車，不可以先被網頁或網址欄拿走。
        if event.type == .leftMouseDown || event.type == .rightMouseDown
            || event.type == .otherMouseDown || event.type == .scrollWheel
            || event.type == .keyDown,
           let controller = event.window?.windowController as? BrowserWindowController,
           controller.handleUserInputTakeover(for: event) {
            WindowManager.shared.noteUserInteraction()
            return
        }
        if event.type == .keyDown, let action = Self.alternateTabSwitchAction(for: event),
           sendAction(action, to: nil, from: self) {
            WindowManager.shared.noteUserInteraction()
            return
        }
        let previous = handlingSendEvent
        handlingSendEvent = true
        super.sendEvent(event)
        handlingSendEvent = previous
    }

    /// 切換分頁的**次要**快捷鍵（主要的 ⇧⌘[ / ⇧⌘] 掛在「視窗」選單上）。
    ///
    /// 選單項目只能承載一個 keyEquivalent，所以 Safari／Chrome 同時支援的
    /// ⌃Tab／⌃⇧Tab 與 Chrome 的 ⌥⌘←／⌥⌘→ 要在這裡攔。必須在 `super.sendEvent`
    /// 之前：⌃Tab 一旦交給 window，會被當成「移動鍵盤焦點」吃掉；而 web view
    /// 是 first responder 時，按鍵會先被網頁拿走。
    private static func alternateTabSwitchAction(for event: NSEvent) -> Selector? {
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        switch (event.keyCode, modifiers) {
        case (48, [.control]):             // ⌃Tab
            return #selector(BrowserWindowController.nextTab(_:))
        case (48, [.control, .shift]):     // ⌃⇧Tab
            return #selector(BrowserWindowController.previousTab(_:))
        case (123, [.command, .option]):   // ⌥⌘←
            return #selector(BrowserWindowController.previousTab(_:))
        case (124, [.command, .option]):   // ⌥⌘→
            return #selector(BrowserWindowController.nextTab(_:))
        default:
            return nil
        }
    }

    @objc func isHandlingSendEvent() -> Bool {
        handlingSendEvent
    }

    @objc func setHandlingSendEvent(_ value: Bool) {
        handlingSendEvent = value
    }

    /// 退出：先等 browser 真的關閉，才讓 AppKit 結束進程。
    ///
    /// 為什麼不能直接 `super.terminate`：那會令 `CefRunMessageLoop` 返回、
    /// 訊息泵停掉，而 `OnBeforeClose` 是 CEF 排在 UI thread 佇列上的非同步工作
    /// —— 泵一停，那個回呼**永遠不會來**，於是 `CefShutdown` 在 browser 還活著
    /// 的時候被呼叫（實測：`DoClose` 有回，`OnBeforeClose` 一次都沒有）。
    ///
    /// 做法：發出關閉請求後**先返回**（訊息泵因此繼續跑），等最後一個
    /// `OnBeforeClose` 才真正 `super.terminate`。
    ///
    /// 2 秒的硬性上限是刻意加的：寧可帶著 browser 硬退，也不可以讓使用者
    /// 按了 ⌘Q 之後 app 卡住不退。這一條比「乾淨關閉」重要。
    override func terminate(_ sender: Any?) {
        if terminationApproved {
            super.terminate(sender)
            return
        }

        if ProcessInfo.processInfo.environment["SCOPE_CEF_TRACE"] != nil {
            NSLog("[scope] terminate 被呼叫（sender=%@）", String(describing: sender))
        }

        let hadBrowsers = CEFEngine.hasOpenBrowsers
        CEFEngine.closeAllBrowsers()

        guard hadBrowsers else {
            terminationApproved = true
            super.terminate(sender)
            return
        }

        guard !waitingForBrowsers else { return }
        waitingForBrowsers = true

        CEFEngine.whenAllBrowsersClosed { [weak self] in
            guard let self, !self.terminationApproved else { return }
            self.terminationApproved = true
            NSApp.terminate(sender)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.terminationApproved else { return }
            NSLog("[scope] 等不到 browser 關閉（2s），直接退出")
            self.terminationApproved = true
            NSApp.terminate(sender)
        }
    }

    // MARK: - 為什麼不在這裡呼叫 CefShutdown
    //
    // 試過在 `super.terminate` 之前呼叫 `CEFEngine.shutdown()`，想讓
    // `CefShutdown` 有個歸宿（`NSApp.terminate` 最終走 `exit()`，
    // `main.swift` 那幾行永遠到不了）。
    //
    // **結果是 SIGTRAP、退出碼 133**，`regress.sh` 當場抓到。原因是 CEF
    // 要求 `CefShutdown` 在訊息泵結束之後才呼叫，而 `terminate` 本身就是
    // run loop 的回呼 —— 在裡面關引擎就是違約。
    //
    // 所以現狀是「browser 關乾淨、引擎交給 OS 回收」。這個取捨是刻意的：
    // 進程即將結束，Chromium 的使用者資料目錄在下次啟動會自行修復
    // （實測連續啟動數十次都沒有出現 "Opening in existing browser session"）。
}
