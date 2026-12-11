import AppKit
import CEFContent

/// CEF 需要知道現在是不是在 `sendEvent:` 裡面，所以要繼承 `NSApplication` 並實作
/// `-isHandlingSendEvent`／`-setHandlingSendEvent:`。**不需要** conform `CefAppProtocol`。
final class ScopeApplication: NSApplication {

    private var handlingSendEvent = false

    /// 已經批准退出，下一次 `terminate` 直接走 `super`。
    private var terminationApproved = false

    /// 避免重複掛 callback。
    private var waitingForBrowsers = false

    override func sendEvent(_ event: NSEvent) {
        // 放在最前：Takeover 的 Esc 不可以先被網頁或網址欄拿走。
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

    /// 切換分頁的**次要**快捷鍵（選單項目只能掛一個）。必須在 `super.sendEvent` 之前攔：
    /// ⌃Tab 會被 window 當成移動焦點，其餘按鍵會先被網頁拿走。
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

    /// 退出：發出關閉請求後**先返回**，等最後一個 `OnBeforeClose` 才真正 `super.terminate`。
    /// 直接 `super.terminate` 會停掉訊息泵，`OnBeforeClose` 就永遠不會來。
    /// 2 秒硬性上限：寧可帶著 browser 硬退，也不可以卡住不退。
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
    // 不可以在 `terminate` 裡呼叫 `CefShutdown`：它必須在訊息泵結束之後才呼叫，否則會 SIGTRAP。
    // 所以只關乾淨 browser，引擎交給 OS 回收。
}
