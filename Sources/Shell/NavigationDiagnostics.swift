import AppKit
import CEFContent

/// 導航狀態、選單灰顯、命令面板、⌘1–⌘9。這些都要真的 CEF 導航與 responder chain。
/// 歷史全部用本機檔案頁製造，離線也跑得出結論。
@MainActor
enum NavigationDiagnostics {

    private static var didSchedule = false
    private static var failures: [String] = []
    private static var controller: BrowserWindowController?
    private static var window: NSWindow?
    /// 下一步的編號。用 `switch` 而不是函式陣列：main-actor 函式塞進陣列會被型別檢查拒絕。
    private static var stepIndex = 0

    // MARK: - 入口

    static func scheduleIfRequested() {
        guard !didSchedule,
              let delay = ProcessInfo.processInfo.environment["SCOPE_NAV_TEST"].flatMap(Double.init)
        else { return }
        didSchedule = true

        // 呼叫時 `CefInitialize` 還未開始，直接排 Timer 會令所有步驟同時到期。
        waitForWindow(attempt: 0, delay: max(delay, 1.0))
    }

    private static func waitForWindow(attempt: Int, delay: Double) {
        guard attempt < 150 else {
            print("nav-test: 等不到可見的視窗")
            exit(2)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            MainActor.assumeIsolated {
                if let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first,
                   let window = controller.window,
                   window.isVisible {
                    start(controller, window, delay: delay)
                } else {
                    waitForWindow(attempt: attempt + 1, delay: delay)
                }
            }
        }
    }

    private static func start(_ controller: BrowserWindowController, _ window: NSWindow, delay: Double) {
        self.controller = controller
        self.window = window
        print("")
        print("== C4：導航、選單狀態、命令面板 ==")

        stepIndex = 0

        // 總時限：任何一步卡住都不可以掛住回歸。
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            MainActor.assumeIsolated {
                print("nav-test: 超時，未完成全部步驟")
                finish()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { advance() }
        }
    }

    // MARK: - 步驟

    private static func initialState() {
        guard let controller = controller else { return finish() }

        // 先確認引擎真的是 Chromium：殘留的 `SingletonLock` 會令 `CefInitialize` 失敗，
        // app 靜靜退回 `StubSurface`，而部分斷言仍然會通過。
        guard controller.debugActiveSurface is CEFSurface else {
            print("  FAIL  引擎沒有啟動（surface 不是 CEFSurface，這一輪的結果沒有意義）")
            print("        檢查 ~/Library/Caches/app.scope.browser/SingletonLock 是否殘留")
            failures.append("引擎未啟動")
            return finish()
        }

        let state = controller.debugNavigationState
        check("只有 1 個分頁", controller.tabCount == 1, "分頁數=\(controller.tabCount)")
        check("初次載入後沒有歷史（canGoBack=false）", !state.canGoBack, state.url ?? "nil")
        check("沒有下一頁（canGoForward=false）", !state.canGoForward, state.url ?? "nil")
        check("選單狀態與導航一致（canGoBack=false）",
              !controller.debugCommandState.canGoBack)
        check("選單狀態與導航一致（canGoForward=false）",
              !controller.debugCommandState.canGoForward)
        advance()
    }

    private static func navigateFirstPage() {
        guard let page = pageURL("selftest") else {
            check("找到本機測試頁 selftest.html", false, "Bundle 內沒有這個資源")
            return finish()
        }
        controller?.debugLoad(page)
        waitUntil("導航到第二頁之後才出現歷史（canGoBack=true）", timeout: 20) {
            controller?.debugNavigationState.canGoBack == true
        }
    }

    private static func backToFirstPage() {
        guard let controller = controller else { return finish() }
        // 走選單動作本身，不直接叫 surface。
        controller.goBack(nil)
        waitUntil("上一頁回到第一頁", timeout: 20) {
            guard let url = controller.debugNavigationState.url else { return false }
            return url.contains("newtab")
        }
    }

    private static func forwardAgain() {
        guard let controller = controller else { return finish() }
        check("回到第一頁後「下一頁」亮起來",
              controller.debugNavigationState.canGoForward,
              "canGoForward=\(controller.debugNavigationState.canGoForward)")
        check("選單狀態同步（canGoForward=true）",
              controller.debugCommandState.canGoForward)
        controller.goForward(nil)
        waitUntil("下一頁回到第二頁", timeout: 20) {
            guard let url = controller.debugNavigationState.url else { return false }
            return url.contains("selftest") && controller.debugNavigationState.canGoForward == false
        }
    }

    /// 面板只列出現在做得到的命令。
    private static func paletteAvailability() {
        guard let controller = controller else { return finish() }
        controller.debugPaletteType("")
        let ids = controller.debugPaletteItems.map(\.id)
        check("面板有「上一頁」", ids.contains("go-back"), ids.joined(separator: ","))
        check("面板沒有「下一頁」（沒有下一頁可去）", !ids.contains("go-forward"),
              ids.joined(separator: ","))
        check("面板有「重新載入」", ids.contains("reload"), ids.joined(separator: ","))
        check("面板列出每個分頁", ids.filter { $0.hasPrefix("switch-tab-") }.count == controller.tabCount,
              "分頁數=\(controller.tabCount)")
        controller.debugHidePalette()
        advance()
    }

    private static func paletteGoBack() {
        guard let controller = controller else { return finish() }
        controller.debugPaletteType("上一頁")
        let first = controller.debugPaletteItems.first
        check("查詢「上一頁」第一條就是它", first?.id == "go-back", first?.title ?? "空清單")
        controller.debugPaletteRunFirst()
        check("執行之後面板收起", !controller.debugPaletteVisible)
        waitUntil("面板執行「上一頁」真的回到第一頁", timeout: 20) {
            guard let url = controller.debugNavigationState.url else { return false }
            return url.contains("newtab")
        }
    }

    private static func paletteGoToURL() {
        guard let controller = controller else { return finish() }
        controller.debugPaletteType("example.com")
        let first = controller.debugPaletteItems.first
        check("打網址時第一條是「前往 …」", first?.id == "goto-url", first?.title ?? "空清單")
        check("候選的網址補上 https", first?.subtitle == "https://example.com",
              first?.subtitle ?? "nil")
        controller.debugPaletteRunFirst()
        let url = controller.debugNavigationState.url ?? "nil"
        check("執行之後載入了該網址", url.hasPrefix("https://example.com"), url)
        check("執行之後焦點交回頁面", focusIsInContent(), responderName())
        advance()
    }

    /// `reload` 是命令字，不可以被 `OmniboxInput.url(for:)` 變成搜尋網址。
    private static func paletteCommandNotURL() {
        guard let controller = controller else { return finish() }
        controller.debugPaletteType("reload")
        let first = controller.debugPaletteItems.first
        check("命令字不會被當成網址", first?.id == "reload", first?.title ?? "空清單")
        controller.debugHidePalette()
        advance()
    }

    private static func paletteNewTab() {
        guard let controller = controller else { return finish() }
        let before = controller.tabCount
        controller.debugPaletteType("new")
        let first = controller.debugPaletteItems.first
        check("查詢「new」第一條是新分頁", first?.id == "new-tab", first?.title ?? "空清單")
        controller.debugPaletteRunFirst()
        check("執行之後多了一個分頁", controller.tabCount == before + 1,
              "前=\(before) 後=\(controller.tabCount)")
        // 新分頁的 browser 是非同步建立的，建好才交得到焦點。
        waitUntil("新分頁取得焦點", timeout: 6) { focusIsInContent() }
    }

    private static func numberKeys() {
        guard let controller = controller, let window = window else { return finish() }
        while controller.tabCount < 5 {
            controller.openNewTab()
        }
        print("  （目前 \(controller.tabCount) 個分頁，測試 ⌘3 / ⌘9 / ⌘1）")
        pressNumber("3", controller, window, expecting: 2)
    }

    private static func pressNumber(_ key: String, _ controller: BrowserWindowController,
                                    _ window: NSWindow, expecting index: Int) {
        let handled = LayoutDump.sendCommandKey(key, in: window)
        // 建立新分頁會阻塞主執行緒，等一下才量得準。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            MainActor.assumeIsolated {
                let actual = controller.debugActiveIndex ?? -1
                check("⌘\(key) 切到第 \(index + 1) 個分頁", actual == index, "實際 index=\(actual)")
                switch key {
                case "3": pressNumber("9", controller, window, expecting: controller.tabCount - 1)
                case "9": pressNumber("1", controller, window, expecting: 0)
                default: check("⌘ 快捷鍵有被選單處理", handled); finish()
                }
            }
        }
    }

    // MARK: - 工具

    private static func pageURL(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "html")
    }

    /// 等一個條件成立。超時記一個失敗但不中止，讓後面的斷言照跑。
    private static func waitUntil(_ label: String, timeout: Double, _ condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        poll(label, deadline: deadline, condition: condition)
    }

    private static func poll(_ label: String, deadline: Date, condition: @escaping () -> Bool) {
        if condition() {
            check(label, true)
            advance()
            return
        }
        if Date() >= deadline {
            check(label, false, "等不到（超時）")
            advance()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated { poll(label, deadline: deadline, condition: condition) }
        }
    }

    private static func advance() {
        let index = stepIndex
        stepIndex += 1
        switch index {
        case 0: initialState()
        case 1: navigateFirstPage()
        case 2: backToFirstPage()
        case 3: forwardAgain()
        case 4: paletteAvailability()
        case 5: paletteGoBack()
        case 6: paletteGoToURL()
        case 7: paletteCommandNotURL()
        case 8: paletteNewTab()
        case 9: numberKeys()
        default: finish()
        }
    }

    private static func check(_ label: String, _ passed: Bool, _ actual: String? = nil) {
        if passed {
            print("  PASS  \(label)")
        } else {
            let detail = actual.map { "（實際：\($0)）" } ?? ""
            print("  FAIL  \(label)\(detail)")
            failures.append(label)
        }
    }

    private static func focusIsInContent() -> Bool {
        guard let window, let surface = controller?.debugActiveSurface as? CEFSurface else {
            return false
        }
        return isInside(window.firstResponder as? NSView, surface.debugContentResponderView)
    }

    private static func responderName() -> String {
        window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    }

    private static func isInside(_ view: NSView?, _ ancestor: NSView?) -> Bool {
        guard let ancestor else { return false }
        var current = view
        while let node = current {
            if node === ancestor { return true }
            current = node.superview
        }
        return false
    }

    private static func finish() {
        print("")
        if failures.isEmpty {
            print("結果：PASS（導航與命令面板）")
            exit(0)
        }
        print("結果：FAIL —— \(failures.joined(separator: "、"))")
        exit(2)
    }
}
