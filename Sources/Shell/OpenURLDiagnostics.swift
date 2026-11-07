import AppKit
import Browser
import Foundation

/// C5 的驗收台：系統開啟網址（預設瀏覽器那條路）。
///
/// 分兩種模式，因為「送網址給我們」有兩條完全不同的入口：
///
/// - `SCOPE_OPENURL_TEST=N`：**模擬**。直接呼叫 `OpenURLRouter.deliver`，
///   驗「網址 → 決策 → 分頁」這一段接線（換掉空白分頁、開新分頁、
///   忽略 `javascript:`、去重）。不需要外部程式配合，可以放進回歸。
/// - `SCOPE_OPENURL_WARM_TEST=N`：**真實 Apple Event**。app 起好之後，
///   外殼用 `open -a Scope <url>` 送一個真的 `GURL` 事件進來（暖啟動）。
///   這一條驗的是「`NSAppleEventManager` 有沒有登記對、scheme 有沒有在
///   `Info.plist` 宣告」，而那兩件事模擬測試永遠驗不到。
///
/// 冷啟動那一條（app 未開時 `open -a Scope <url>`）沒有環境變數可用
/// （實測 `open` 不繼承 shell 的 env），所以由 `scripts/browser-test.sh`
/// 直接讀會話資料庫核對。
@MainActor
enum OpenURLDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0
    private static var baseline = 0
    private static var expected: [URL] = []

    static func scheduleIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if let delay = env["SCOPE_OPENURL_TEST"].flatMap(Double.init) {
            after(delay) { runSimulated() }
            return
        }
        if let delay = env["SCOPE_OPENURL_WARM_TEST"].flatMap(Double.init) {
            if let raw = env["SCOPE_OPENURL_EXPECT"] {
                expected = raw.split(separator: ",").compactMap {
                    URL(string: String($0).trimmingCharacters(in: .whitespaces))
                }
            }
            after(delay) { startWarm() }
        }
    }

    // MARK: - 工具

    private static func check(_ ok: Bool, _ message: String) {
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { body() }
        }
    }

    private static func poll(until condition: @escaping @MainActor () -> Bool,
                             timeout: Double,
                             then body: @escaping @MainActor () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func attempt() {
            if condition() || Date() > deadline {
                body()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                MainActor.assumeIsolated { attempt() }
            }
        }
        attempt()
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS" : "結果：FAIL（\(failures) 條）")
        if ProcessInfo.processInfo.environment["SCOPE_OPENURL_QUIT"] != nil {
            exit(failures == 0 ? 0 : 1)
        }
    }

    private static func findController() -> BrowserWindowController? {
        NSApp.windows.compactMap { $0.windowController as? BrowserWindowController }.first
    }

    private static var testPage: URL {
        Bundle.main.url(forResource: "selftest", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-no-selftest.html")
    }

    private static func url(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            fatalError("測試網址寫錯了：\(string)")
        }
        return url
    }

    private static func describe(_ controller: BrowserWindowController) -> String {
        controller.debugTabs
            .map { "\($0.index):\($0.url)\($0.isActive ? "*" : "")" }
            .joined(separator: " ")
    }

    // MARK: - 模擬（決策 + 接線）

    private static func runSimulated() {
        guard let controller = findController() else {
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller

        // 由已知狀態開始：一個空白分頁。其他診斷留下的分頁會令
        // 「有沒有重用空白分頁」這一條失去意義。
        controller.debugCloseAllTabs()
        controller.openNewTab()
        guard controller.debugTabs.count == 1 else {
            check(false, "測試開始時只有一個分頁（現在 \(controller.debugTabs.count)）")
            return finish()
        }

        OpenURLRouter.shared.resetCountersForDiagnostics()

        let a = url("https://one.example/alpha")
        OpenURLRouter.shared.deliver([a])
        check(controller.debugTabs.count == 1,
              "唯一的空白分頁被換掉，沒有變成兩個（現在 \(controller.debugTabs.count)）")
        check(controller.debugTabs.first?.url == a.absoluteString,
              "分頁的網址就是送進來的網址（現在 \(controller.debugTabs.first?.url ?? "nil")）")
        check(controller.debugTabs.first?.isActive == true,
              "換掉之後仍然是 active")
        check(!controller.debugTabs.contains { $0.url == "about:blank" },
              "沒有留下 about:blank")

        // 第二個網址：已經不是空白分頁了，一定要開新分頁。
        let b = url("https://two.example/beta")
        OpenURLRouter.shared.deliver([b])
        check(controller.debugTabs.count == 2,
              "第二個網址開新分頁（現在 \(controller.debugTabs.count)）")
        check(controller.debugTabs.first?.url == a.absoluteString,
              "第一個分頁沒有被覆蓋（現在 \(controller.debugTabs.first?.url ?? "nil")）")
        check(controller.debugTabs.last?.url == b.absoluteString,
              "新分頁是最後那一個，網址正確")
        check(controller.debugTabs.last?.isActive == true,
              "新分頁取得焦點（使用者按了連結就應該看到它）")

        // 一次兩個：第一個前景、第二個背景。
        let c = url("https://three.example/gamma")
        let d = url("https://four.example/delta")
        OpenURLRouter.shared.deliver([c, d])
        check(controller.debugTabs.count == 4,
              "一次兩個網址開兩個分頁（現在 \(controller.debugTabs.count)）")
        check(controller.debugTabs.map(\.url).suffix(2) == [c.absoluteString, d.absoluteString],
              "兩個新分頁的次序與送進來的一致")
        check(controller.debugTabs[2].isActive && !controller.debugTabs[3].isActive,
              "只有第一個取得焦點（兩個都搶焦點會令使用者不知道自己在哪一頁）")

        // 不認識的 scheme：不處理，也不可以開一個空白分頁。
        let script = url("javascript:alert(1)")
        OpenURLRouter.shared.deliver([script])
        check(controller.debugTabs.count == 4,
              "javascript: 被忽略，沒有開分頁（現在 \(controller.debugTabs.count)）")

        // 同一個網址送兩次（Finder 有時會這樣）：只開一個。
        let e = url("https://five.example/epsilon")
        OpenURLRouter.shared.deliver([e, e])
        check(controller.debugTabs.count == 5,
              "重複的網址只開一個分頁（現在 \(controller.debugTabs.count)）")

        check(OpenURLRouter.shared.deliveryCount == 5,
              "五批網址都經過 router（現在 \(OpenURLRouter.shared.deliveryCount)）")
        check(OpenURLRouter.shared.queuedCount == 0,
              "視窗已經接手，所以沒有積壓（現在 \(OpenURLRouter.shared.queuedCount)）")

        print("  [state] \(describe(controller))")
        finish()
    }

    // MARK: - 真實 Apple Event（暖啟動）

    private static func startWarm() {
        guard let controller = findController() else {
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller

        // 刻意令分頁數 > 1 而且不是空白頁：這樣「開新分頁」與
        // 「換掉空白分頁」兩條路徑的結果不同，斷言才有分辨能力。
        controller.openNewTab(url: testPage)
        baseline = controller.debugTabs.count

        // 這一行是給外殼的握手訊號：見到它才可以送 Apple Event，
        // 否則事件可能在視窗接手之前就到（那條路徑由冷啟動測試覆蓋）。
        print("OPENURL-READY tabs=\(baseline)")
        poll(until: { controller.debugTabs.count > baseline },
             timeout: 25) {
            let tabs = controller.debugTabs
            check(tabs.count == baseline + 1,
                  "系統送來的網址開了一個新分頁（\(baseline) → \(tabs.count)）")
            check(tabs.first?.url == "about:blank",
                  "原本的空白分頁沒有被覆蓋（現在 \(tabs.first?.url ?? "nil")）")
            if let expectedURL = expected.first {
                check(tabs.last?.url == expectedURL.absoluteString,
                      "新分頁載入的是送進來的網址（現在 \(tabs.last?.url ?? "nil")）")
            }
            check(tabs.last?.isActive == true, "新分頁取得焦點")
            check(OpenURLRouter.shared.systemDeliveryCount > 0,
                  "網址是系統經 application(_:open:) 送進來的（現在 \(OpenURLRouter.shared.systemDeliveryCount)）")
            print("  [state] \(describe(controller))")
            finish()
        }
    }
}
