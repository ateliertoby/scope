import AppKit
import CEFContent

/// C4 診斷：導航狀態、選單灰顯、命令面板的導航命令、⌘1–⌘9。
///
/// 為什麼是「跑一次真的 app」而不是單元測試：這四件事的真相全部住在
/// CEF 的導航控制器與 AppKit 的 responder chain 裡 ——
/// `canGoBack` 要等一次真的 navigation commit，⌘3 要真的經過
/// `performKeyEquivalent → target(forAction:)`。測試進程兩者都沒有。
///
/// 全部用**本機檔案頁**製造歷史，不碰網絡：`example.com` 那一步只看
/// `currentURL`（`load()` 會即時設定），所以離線也照樣跑得出結論。
@MainActor
enum NavigationDiagnostics {

    private static var didSchedule = false
    private static var failures: [String] = []
    private static var controller: BrowserWindowController?
    private static var window: NSWindow?
    /// 下一步的編號。
    ///
    /// 用編號 + `switch` 而不是 `[() -> Void]` 陣列：把主執行緒隔離的函式
    /// 塞進函式陣列會被型別檢查拒絕，而它的錯誤訊息講的是「非同步呼叫」，
    /// 完全指不到真正的原因。編號寫法沒有這個問題，也更容易讀。
    private static var stepIndex = 0

    // MARK: - 入口

    static func scheduleIfRequested() {
        guard !didSchedule,
              let delay = ProcessInfo.processInfo.environment["SCOPE_NAV_TEST"].flatMap(Double.init)
        else { return }
        didSchedule = true

        // 等視窗上屏：`boot()` 呼叫這個函式時 `CefInitialize` 都還未開始，
        // 直接排 Timer 會令所有步驟在 run loop 一開波就同時到期（§5.2 的坑）。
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

        // 有上限：任何一步卡住都不可以令回歸測試掛住（最長 120 秒）。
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

    /// 只有一個分頁、沒有任何歷史 —— 上一頁／下一頁必須是灰的。
    private static func initialState() {
        guard let controller = controller else { return finish() }

        // 第零件事：確認引擎真的是 Chromium。
        //
        // 2026-11-01 實測踩到：上一個實例被 SIGTERM 之後，Chromium 的
        // `SingletonLock` 留在 `~/Library/Caches/app.scope.browser/`，下一次
        // `CefInitialize` 直接回 false（"Failed to create SingletonLock …
        // Aborting now"），app 靜靜退回 `StubSurface`。
        // 於是 `canGoBack` 永遠 false、⌘1–9 照樣通過 —— 一整輪看起來「跑了」，
        // 其實一個 CEF 斷言都沒有驗到。所以先驗引擎，再驗其他。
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

    /// 導航到第二頁 → 上一頁才亮起來。這是 C4 的核心斷言。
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
        // 走選單動作本身（`goBack(_:)`），不是直接叫 surface ——
        // 要驗的就是「選單那條路」。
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

    /// 面板只列出「現在真的做得到」的命令：有上一頁、沒有下一頁。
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

    /// 在面板打「上一頁」，Enter → 真的回到上一頁，而且面板收起。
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

    /// 在面板打網址：不能是死路。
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

    /// 陷阱：`reload` 是命令字，不是網址。
    ///
    /// 若用 `OmniboxInput.url(for:)`（會把任何字變成 DuckDuckGo 搜尋網址），
    /// 這裡的第一條就會是「前往 https://duckduckgo.com/?q=reload」——
    /// 於是命令面板永遠選不到命令。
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
        // 新分頁的 CEF browser 是非同步建立的，焦點要等它建好才交得過去。
        waitUntil("新分頁取得焦點", timeout: 6) { focusIsInContent() }
    }

    /// ⌘1–⌘9 走的是真正的 key equivalent → responder chain。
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
        // CEF 建立新分頁會阻塞主執行緒，切換之後要給它一點時間才量得準。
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

    /// 等一個條件成立；成立就下一步，超時就記一個失敗再下一步。
    ///
    /// 超時由 10 秒放寬到 20 秒（2026-11-12）：機器負載 6.8 時，一個
    /// `file://` 頁面的 `didFinishLoad` 可以晚幾秒才來，而 10 秒不夠 ——
    /// 那一次回歸有 8 條紅全部是這一條的下游。這一條要答的是「歷史會不會
    /// 出現」，不是「幾快出現」。
    ///
    /// 超時**不中止**：後面的斷言仍然會跑，一次就看到全部問題比逐個修快。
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
