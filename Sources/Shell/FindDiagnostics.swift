import AppKit
import Browser
import CEFContent
import Foundation

/// 頁內搜尋（⌘F）診斷：焦點、逐 tab 的 `n/m`、`findNext` 的接線。
/// 用法：`SCOPE_FIND_TEST=2 ./build/Scope.app/Contents/MacOS/Scope`（引擎啟動後等幾秒）
@MainActor
enum FindDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0
    /// 不可以寫死 0：controller 啟動時已經開了一個 about:blank。
    private static var tabAIndex = 0

    /// 兩頁的出現次數不同，才分得出是哪一頁的結果。
    private static let occurrencesA = 17
    private static let occurrencesB = 3

    private static var pageA: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("scope-find-a.html")
    }
    private static var pageB: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("scope-find-b.html")
    }

    static func scheduleIfRequested() {
        guard let delay = ProcessInfo.processInfo.environment["SCOPE_FIND_TEST"].flatMap(Double.init) else {
            return
        }
        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { start() }
        }
    }

    private static func check(_ ok: Bool, _ message: String) {
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    /// 等一個條件成立。逾時也會呼叫 `then`，讓後面的斷言指出哪個值不對。
    /// 上限放寬到 15 秒：機器忙時 Chromium 會先回匹配數，ordinal 很遲才到。
    private static func wait(_ timeout: Double = 15.0,
                             _ condition: @escaping @MainActor () -> Bool,
                             then: @escaping @MainActor () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if condition() || Date() > deadline {
                then()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated { poll() }
            }
        }
        poll()
    }

    // MARK: - 流程

    private static func start() {
        guard let controller = NSApp.windows
            .compactMap({ $0.windowController as? BrowserWindowController })
            .first else {
            // 一定要經 `check`：直接 print「FAIL」不會加 `failures`，最後會印出 PASS。
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller

        writePage(pageA, title: "Find A", count: occurrencesA)
        writePage(pageB, title: "Find B", count: occurrencesB)

        // key equivalent 要經 key window；兩層都要激活，單靠 `NSApp.activate` 視窗未必是 key。
        // 不用 `open -a`：同一個 bundle 由 CLI 啟動時會靜默失敗（-600）。
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])

        controller.openNewTab(url: pageA)
        waitForPage(count: occurrencesA) {
            stepShowBar()
        }
    }

    /// 走主選單的 key equivalent，同時驗到選單項目與 responder chain。
    private static func stepShowBar() {
        guard let controller, let window = controller.window else { return finish() }
        WindowActivation.ensureKey(window) {
            showBarAndContinue(controller: controller, window: window)
        }
    }

    private static func showBarAndContinue(controller: BrowserWindowController, window: NSWindow) {
        let handled = LayoutDump.sendCommandKey("f", in: window)
        check(handled, "⌘F 由主選單接手（key equivalent 有對到）")
        check(controller.debugFindBarVisible, "find bar 出現了")
        check(controller.debugFindFocused, "焦點在輸入框（否則接下來打的字會掉進頁面）")
        stepType()
    }

    /// 用真的鍵盤事件打字：焦點若在頁面，字會落到 DOM 而不是 find bar。
    private static func stepType() {
        guard let controller, let window = controller.window else { return finish() }
        type("needle", in: window)

        // 要等到有 active match：新搜尋會先回匹配數、ordinal = 0，
        // 補送 findNext 之後才變 `1/17`。不可以放寬成接受 `–/17`。
        wait {
            controller.debugActiveFind.matchCount != nil
                && controller.debugActiveFind.activeOrdinal != nil
        } then: {
            check(controller.debugFindQuery == "needle",
                  "打的字真的進了 find bar 的輸入框（現在是「\(controller.debugFindQuery)」）")
            check(controller.debugFindSummary == "1/\(occurrencesA)",
                  "即時搜尋顯示 1/\(occurrencesA)（現在是「\(controller.debugFindSummary)」）")
            stepNext()
        }
    }

    /// Enter → 下一個；`findNext` 錯了會永遠停在 1。
    private static func stepNext() {
        guard let controller, let window = controller.window else { return finish() }
        sendReturn(shift: false, in: window)
        wait { controller.debugFindSummary == "2/\(occurrencesA)" } then: {
            check(controller.debugFindSummary == "2/\(occurrencesA)",
                  "Enter 跳到 2/\(occurrencesA)（現在是「\(controller.debugFindSummary)」）")
            stepPrevious()
        }
    }

    /// ⇧Enter → 上一個，並由第一個繞回最後一個。
    private static func stepPrevious() {
        guard let controller, let window = controller.window else { return finish() }
        sendReturn(shift: true, in: window)
        wait { controller.debugFindSummary == "1/\(occurrencesA)" } then: {
            check(controller.debugFindSummary == "1/\(occurrencesA)",
                  "⇧Enter 回到 1/\(occurrencesA)（現在是「\(controller.debugFindSummary)」）")

            sendReturn(shift: true, in: window)
            wait { controller.debugFindSummary == "\(occurrencesA)/\(occurrencesA)" } then: {
                check(controller.debugFindSummary == "\(occurrencesA)/\(occurrencesA)",
                      "在第一個再按上一個 → 繞到最後一個（現在是「\(controller.debugFindSummary)」）")
                stepNoMatch()
            }
        }
    }

    private static func stepNoMatch() {
        guard let controller else { return finish() }
        controller.debugTypeInFindBar("zzzz-not-here")
        wait {
            controller.debugActiveFind.matchCount == 0
        } then: {
            check(controller.debugFindSummary == "0/0",
                  "找不到時顯示 0/0（現在是「\(controller.debugFindSummary)」）")
            stepOtherTab()
        }
    }

    private static func stepOtherTab() {
        guard let controller else { return finish() }
        controller.debugTypeInFindBar("needle")
        wait { controller.debugActiveFind.matchCount == occurrencesA } then: {
            tabAIndex = controller.debugActiveIndex ?? tabAIndex
            controller.openNewTab(url: pageB)
            waitForPage(count: occurrencesB) {
                controller.debugShowFindBar()
                controller.debugTypeInFindBar("needle")
                wait {
                    controller.debugActiveFind.matchCount == occurrencesB
                } then: {
                    dump("第二個分頁搜尋後", controller)
                    check(controller.debugFindSummary == "1/\(occurrencesB)",
                          "第二個分頁顯示自己的 1/\(occurrencesB)（現在是「\(controller.debugFindSummary)」）")
                    check(controller.debugTabFindCount(at: tabAIndex) == occurrencesA,
                          "第一個分頁仍然記得自己的 \(occurrencesA) 個")
                    stepSwitchBack()
                }
            }
        }
    }

    private static func stepSwitchBack() {
        guard let controller else { return finish() }
        controller.debugActivate(index: tabAIndex)
        dump("切回第一個分頁", controller)
        wait { controller.debugFindSummary.contains("/\(occurrencesA)") } then: {
            check(controller.debugFindBarVisible, "切回有搜尋的分頁 → bar 仍然在")
            check(controller.debugFindSummary.hasPrefix("1/")
                    && controller.debugFindSummary.hasSuffix("/\(occurrencesA)"),
                  "顯示的是這一頁自己的 n/\(occurrencesA)（現在是「\(controller.debugFindSummary)」）")
            stepEscape()
        }
    }

    private static func stepEscape() {
        guard let controller, let window = controller.window else { return finish() }
        sendEscape(in: window)
        wait { !controller.debugFindBarVisible } then: {
            check(!controller.debugFindBarVisible, "ESC 關掉 find bar")
            check(!controller.debugActiveFind.canStep,
                  "關掉之後「找下一個」不再可用（狀態已清）")
            check(!controller.debugFindFocused, "ESC 之後輸入框不再持有焦點")
            print("  [state] 焦點：\(controller.debugFocusIdentities)")
            print("  [state] 祖先鏈：\(controller.debugFocusAncestry)")
            check(controller.debugFocusIsInContent,
                  "焦點回到頁面（現在 first responder = \(controller.debugFocusDescription)）")
            finish()
        }
    }

    // MARK: - 測試頁與輸入

    private static func writePage(_ url: URL, title: String, count: Int) {
        let body = (1...count)
            .map { "<p>第 \($0) 段：needle 出現在這裡。</p>" }
            .joined()
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>\(title)</title>
        <body style="font: 16px -apple-system">\(body)</body>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 等 `<p>` 的數目對了才搜尋：網址變了的時候 DOM 可能仍然是空的。
    private static func waitForPage(count: Int, then: @escaping @MainActor () -> Void) {
        guard let controller, let surface = controller.debugActiveCEFSurface else {
            check(false, "目前分頁有 CEFSurface（引擎起來了）")
            return finish()
        }
        var attempts = 0
        func probe() {
            attempts += 1
            surface.debugProbe("String(document.querySelectorAll('p').length)") { result in
                MainActor.assumeIsolated {
                    if result == String(count) || attempts > 40 {
                        if result != String(count) {
                            print("  [probe] 頁面段落數 = \(result)（期望 \(count)）")
                        }
                        // find 掃描 render tree，剛 insert 完可能只找到一部分。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            MainActor.assumeIsolated { then() }
                        }
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        MainActor.assumeIsolated { probe() }
                    }
                }
            }
        }
        probe()
    }

    private static func type(_ text: String, in window: NSWindow) {
        for character in text {
            let string = String(character)
            guard let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: string,
                charactersIgnoringModifiers: string,
                isARepeat: false,
                keyCode: 0
            ) else { continue }
            post(event)
        }
    }

    /// 放入事件隊列而不是直接 `sendEvent`：只有經隊列取出，`NSApp.currentEvent` 才會是它，
    /// 而 ⇧Enter 只能靠 `currentEvent.modifierFlags` 分辨。
    private static func post(_ event: NSEvent) {
        NSApp.postEvent(event, atStart: false)
    }

    /// 送 Enter／⇧Enter，同樣要令 `NSApp.currentEvent` 有值。
    private static func sendReturn(shift: Bool, in window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: shift ? [.shift] : [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ) else { return }
        post(event)
    }

    private static func sendEscape(in window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) else { return }
        post(event)
    }

    private static func dump(_ tag: String, _ controller: BrowserWindowController) {
        let counts = (0..<controller.debugTabs.count).map { index -> String in
            "\(index):\(controller.debugTabFindCount(at: index).map(String.init) ?? "nil")"
        }
        print("  [state] \(tag)：active=\(controller.debugActiveIndex.map(String.init) ?? "nil")"
              + " find=\(counts.joined(separator: " "))"
              + " bar=\(controller.debugFindBarVisible)"
              + " summary=「\(controller.debugFindSummary)」")
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS" : "結果：FAIL（\(failures) 項）")
        if ProcessInfo.processInfo.environment["SCOPE_FIND_QUIT"] != nil {
            NSApp.terminate(nil)
        }
    }
}
