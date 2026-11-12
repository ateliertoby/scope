import AppKit
import Browser
import CEFContent
import Foundation

/// C2 的驗收台：頁內搜尋（⌘F）。
///
/// 為甚麼需要真 app：`find` 本身是一行呼叫，真正會錯的是**接線**——
/// 焦點有沒有落在輸入框（沒有就變成「打了字，字跑到頁面」）、
/// 結果有沒有對應到正確的分頁（`n/m` 是逐 tab 的）、
/// 按「下一個」有沒有帶 `findNext: true`（錯了就永遠停在第一個）。
/// 這三樣都只有在真的 CEF + 真的視窗裡才驗得到。
///
/// 用法：`SCOPE_FIND_TEST=2 ./build/Scope.app/Contents/MacOS/Scope`
/// （數字 = 引擎啟動後等幾秒才開始）
@MainActor
enum FindDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0
    /// 測試頁 A 在 tab strip 的位置。**不可以寫死 0**：controller 啟動時
    /// 已經開了一個 about:blank（index 0），A 是第二個。第一版就是這樣
    /// 把「切回第一個分頁」切到空白頁，然後讀到一個看似合理的錯結果。
    private static var tabAIndex = 0

    /// 測試頁用兩個不同的出現次數，`n/m` 才有可能分辨「哪一頁的結果」。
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

    /// 等一個條件成立；逾時也會呼叫 `then`。
    ///
    /// **逾時不中斷流程**：讓後面的斷言自己去紅，輸出才會指出
    /// 「哪一個值不對」，而不是一句「逾時」—— 後者無法分辨
    /// 「功能壞了」與「等得不夠久」。
    /// 等非同步結果（Chromium 的 find 回呼）的預設上限。
    ///
    /// 4 秒 → 8 秒 → 15 秒（2026-11-12）：機器負載 6.2–6.8 時，`即時搜尋顯示 1/17` 這條
    /// 會量到 `–/17`（Chromium 回了 17 個匹配、ordinal 仍然是 0，而我們補送的
    /// findNext 還在 renderer 的隊列裡）。這仍然不是產品行為的判定 —— 它要答
    /// 的是「結果會不會來」，不是「幾快來」。真正該看的是下面印出來的時間。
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
            // 一定要經 `check`：直接 print「FAIL」不會加 `failures`，
            // 於是「甚麼都沒跑到」會印出「結果：PASS」—— 第一次跑就是這樣
            // 得到一個假的通過。這也是本專案第三次「量度工具本身壞了」。
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller

        writePage(pageA, title: "Find A", count: occurrencesA)
        writePage(pageB, title: "Find B", count: occurrencesB)

        // 真實使用者的路徑要經過 key window 的 responder chain，所以先激活。
        //
        // 兩層都用：`NSApp.activate` 有時只把 app 帶到前面，window 仍然不是
        // key；`NSRunningApplication.activate` 會連視窗一齊帶上來。
        // 不靠外部 `open -a`：那個在「同一個 bundle 已經由 CLI 啟動」時會
        // 回 -600（procNotFound），而且失敗是靜默的 —— 第一版就是這樣跑出
        // 「⌘F 有 intercept 但 bar 沒有出現」這種看不懂的結果。
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])

        controller.openNewTab(url: pageA)
        waitForPage(count: occurrencesA) {
            stepShowBar()
        }
    }

    /// ⌘F：真的走主選單的 key equivalent，不是直接叫 controller 的方法。
    ///
    /// 這一條會同時驗到「選單項目指向的方法存在」與「responder chain 找得到
    /// window controller」—— M1 撞過：動作放在 contentView 時，first responder
    /// 一變成 NSWindow，⌘T／⌘W 就全部靜默失效。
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

    /// 真的用鍵盤打字，不用 `debugTypeInFindBar`。
    ///
    /// 這一格是回歸項目「⌘F 之後打字會進入 find 而不是頁面」的實測版：
    /// 若焦點其實在頁面，字會落到 DOM 上，而 find bar 的輸入框仍然是空的。
    private static func stepType() {
        guard let controller, let window = controller.window else { return finish() }
        type("needle", in: window)

        // 打字會即時觸發搜尋，結果是非同步回來的。
        //
        // 等到「有計數**而且**有 active match」才算穩定：Chromium 對一次新的
        // 搜尋會先回 `17` 個匹配、ordinal = 0，我們補送一次 findNext 之後
        // 才變 `1/17`。只等 `matchCount != nil` 會剛好停在那一格 ——
        // 2026-11-08 就是這樣紅了一次（顯示 `–/17`，而產品其實幾十毫秒後
        // 就會變成 `1/17`）。這是斷言搶在穩態之前，不是產品錯；
        // 但也不能因此改成「接受 –/17」，那會令真正的壞掉變得看不出來。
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

    /// Enter → 下一個。這一步驗的是 `findNext: true`（錯了會永遠停在 1）。
    private static func stepNext() {
        guard let controller, let window = controller.window else { return finish() }
        sendReturn(shift: false, in: window)
        wait { controller.debugFindSummary == "2/\(occurrencesA)" } then: {
            check(controller.debugFindSummary == "2/\(occurrencesA)",
                  "Enter 跳到 2/\(occurrencesA)（現在是「\(controller.debugFindSummary)」）")
            stepPrevious()
        }
    }

    /// ⇧Enter → 上一個；由上一個再繞回最後一個（wrap）。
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

    /// 找不到：`0/0`，不是空白也不是 `…`。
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

    /// 逐 tab：另一頁有 3 個，搜尋結果必須跟著分頁走。
    private static func stepOtherTab() {
        guard let controller else { return finish() }
        controller.debugTypeInFindBar("needle")
        wait { controller.debugActiveFind.matchCount == occurrencesA } then: {
            tabAIndex = controller.debugActiveIndex ?? tabAIndex
            controller.openNewTab(url: pageB)
            waitForPage(count: occurrencesB) {
                // 這裡不用再 unwrap：外面的 `guard let controller` 已經把
                // 它綁成非 optional，閉包捕捉到的就是那個。
                controller.debugShowFindBar()
                controller.debugTypeInFindBar("needle")
                wait {
                    controller.debugActiveFind.matchCount == occurrencesB
                } then: {
                    dump("第二個分頁搜尋後", controller)
                    check(controller.debugFindSummary == "1/\(occurrencesB)",
                          "第二個分頁顯示自己的 1/\(occurrencesB)（現在是「\(controller.debugFindSummary)」）")
                    // 第一個分頁的狀態不可以被蓋掉。
                    check(controller.debugTabFindCount(at: tabAIndex) == occurrencesA,
                          "第一個分頁仍然記得自己的 \(occurrencesA) 個")
                    stepSwitchBack()
                }
            }
        }
    }

    /// 切回第一個分頁：bar 顯示它自己的 `n/17`，不是 `1/3`。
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

    /// ESC：關掉 bar、清掉狀態，焦點回到頁面。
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

    /// 等頁面真的畫好：`<p>` 的數目對了才開始搜尋。
    ///
    /// 只等「網址變了」不夠 —— 那時 DOM 可能仍然是空的，
    /// 搜尋會得到 0，而症狀看起來像「搜尋壞了」。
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
                        // 給 layout 一點時間：find 是掃描 render tree，
                        // 剛 insert 完就掃可能只找到一部分。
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

    /// 把事件放入 app 的事件隊列（不是直接 `sendEvent`）。
    ///
    /// 差別是決定性的：只有經隊列取出的事件，`NSApp.currentEvent` 才會是它；
    /// 直接 `sendEvent` 的話 `currentEvent` 仍然是上一個滑鼠事件（trace 實測
    /// `app=8/0`，8 = mouseEntered）。而 ⇧Enter 與 Enter 的分辨只能靠
    /// `NSApp.currentEvent.modifierFlags` —— `doCommandBy` 收不到 event。
    ///
    /// 第一版用 `window.sendEvent`，於是 ⇧Enter 永遠被當成 Enter，
    /// 而且「一路向下」看起來像正常。
    private static func post(_ event: NSEvent) {
        NSApp.postEvent(event, atStart: false)
    }

    /// 送 Enter／⇧Enter。
    ///
    /// 經 `NSApp.sendEvent` 而不是 `window.sendEvent`：只有前者會令
    /// `NSApp.currentEvent` 有值，而 `control(_:textView:doCommandBy:)` 收不到
    /// event，⇧Enter 與 Enter 的分辨只能靠 `NSApp.currentEvent.modifierFlags`。
    /// 第一版走 `window.sendEvent`，於是 ⇧Enter 永遠被當成 Enter ——
    /// 而錯誤的方向是「一路向下」，看起來像搜尋正常。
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

    /// 印出「四個會互相矛盾的值」。查逐 tab 的 bug 時，單看一個數字不夠。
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
