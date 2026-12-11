import AppKit
import CEFContent

/// 多分頁診斷：切換不重載、關閉放掉 renderer、resize 跟隨、背景分頁不燒 CPU、開關多次不累積。
@MainActor
enum TabsDiagnostics {

    // MARK: - 狀態

    private static var controller: BrowserWindowController?
    private static var window: NSWindow?
    private static var steps: [@MainActor () -> Void] = []
    private static var cursor = 0
    private static var failures: [String] = []

    private static var baselineRendererCount = 0
    private static var firstRoundRendererCount = 0
    private static var peakFootprint: UInt64 = 0
    private static var tabCount = 0

    // MARK: - 入口

    /// `SCOPE_TABS_TEST=N`：開 N 個分頁，跑完整個流程。
    static func scheduleIfRequested() {
        guard let count = ProcessInfo.processInfo.environment["SCOPE_TABS_TEST"]
            .flatMap(Int.init), count > 0 else {
            return
        }
        tabCount = count
        waitForWindow(attempt: 0)
    }

    private static func waitForWindow(attempt: Int) {
        guard attempt < 120 else {
            print("[tabs] 等不到視窗，放棄")
            exit(2)
        }
        after(0.2) {
            guard let controller = NSApp.windows
                .compactMap({ $0.windowController as? BrowserWindowController })
                .first,
                let window = controller.window,
                window.isVisible,
                let surface = controller.debugActiveCEFSurface,
                surface.isBrowserCreated
            else {
                waitForWindow(attempt: attempt + 1)
                return
            }
            self.controller = controller
            self.window = window
            start()
        }
    }

    // MARK: - 流程

    private static func start() {
        print("")
        print("== C3：\(tabCount) 個分頁 ==")

        let baseline = ProcessSampler.children()
        baselineRendererCount = ProcessSampler.renderers().count
        print("[tabs] 基準（1 個分頁，新分頁頁面）")
        printSample(baseline)

        // 包一層 closure：`@MainActor` 方法參照直接放入陣列，Swift 6 會報錯。
        steps = [
            { openTabs() },
            { measureIdleCPUStep() },
            { switchWithoutReloadStep() },
            { resizeStep() },
            { hiddenResizeStep() },
            { closeHalfStep() },
            { closeAllStep() },
            { leakCheckOpenStep() },
            { leakCheckCloseStep() },
        ]
        advance()
    }

    // MARK: - 步驟

    private static func openTabs() {
        print("[tabs] 開到 \(tabCount) 個分頁…")
        while controller!.tabCount < tabCount {
            controller!.openNewTab()
        }
        after(6.0) {
            sample("① \(tabCount) 個分頁")
            firstRoundRendererCount = ProcessSampler.renderers().count
            advance()
        }
    }

    private static func measureIdleCPUStep() {
        let before = rendererCPU()
        after(2.0) {
            let delta = rendererCPU() >= before ? rendererCPU() - before : 0
            let seconds = Double(delta) / 1_000_000_000
            print(String(format: "[tabs] 閒置 2.0s：renderer CPU 合計 %.3fs（%.1f%% of one core）",
                         seconds, seconds / 2.0 * 100))
            // 門檻很寬鬆：這不是效能測試，只是抓背景分頁失控地繪製。
            check("背景分頁沒有持續燒 CPU", seconds < 1.0,
                  detail: String(format: "%.3fs / 2s", seconds))
            advance()
        }
    }

    private static func switchWithoutReloadStep() {
        // 開完之後 active 是最後一個，設標記之前要先切回第 1 個。
        controller!.debugActivate(index: 0)
        after(0.8) {
            setMarker { marker in
                guard let marker else {
                    check("切換不重載", false, detail: "設定標記失敗")
                    advance()
                    return
                }
                print("[tabs] 分頁 1 設定標記 → \(marker)")

                // 對照組：不切換再讀一次，分辨「探針讀不到」與「切換會重載」。
                probe("window.__scopeMark + '|' + location.href + '|' + document.readyState") { again in
                    print("[tabs] 對照（未切換）→ \(again)")
                    check("對照組：未切換時讀得到標記", again.hasPrefix(marker),
                          detail: "讀到 \(again)")

                controller!.debugActivate(index: tabCount - 1)
                after(1.0) {
                    controller!.debugActivate(index: 0)
                    after(1.0) {
                        probe("window.__scopeMark") { value in
                            print("[tabs] 切走再切回後讀到 → \(value)")
                            check("切換不重載（JS 變數仍在）", value.hasPrefix(marker),
                                  detail: "期望 \(marker)，讀到 \(value)")
                            advance()
                        }
                    }
                }
                }
            }
        }
    }

    private static func resizeStep() {
        probe("String(document.documentElement.clientWidth)") { before in
            let original = window!.frame
            window!.setFrame(NSRect(x: original.origin.x, y: original.origin.y,
                                    width: 900, height: 700), display: true)
            print("[tabs] 視窗寬 1180 → 900，等待重排…")

            after(1.2) {
                probe("String(document.documentElement.clientWidth)") { afterWidth in
                    print("[tabs] 頁面 clientWidth \(before) → \(afterWidth)")
                    let value = Double(afterWidth.trimmingCharacters(in: .whitespaces)) ?? -1
                    check("內容跟隨視窗 resize", abs(value - 900) <= 24,
                          detail: "clientWidth=\(afterWidth)，期望 ≈900")

                    window!.setFrame(original, display: true)
                    after(0.6) { advance() }
                }
            }
        }
    }

    private static func hiddenResizeStep() {
        controller!.debugActivate(index: tabCount - 1)
        after(0.8) {
            let original = window!.frame
            window!.setFrame(NSRect(x: original.origin.x, y: original.origin.y,
                                    width: 1100, height: 760), display: true)
            after(1.0) {
                controller!.debugActivate(index: 0)
                after(1.0) {
                    probe("String(document.documentElement.clientWidth)") { width in
                        let value = Double(width.trimmingCharacters(in: .whitespaces)) ?? -1
                        print("[tabs] 在別的分頁 resize，切回來後 clientWidth = \(width)")
                        // 隱藏中的分頁也要即時 resize，否則切回來會閃一下。
                        check("隱藏中的分頁也跟隨 resize", value > 900,
                              detail: "clientWidth=\(width)，期望 > 900")
                        window!.setFrame(original, display: true)
                        after(0.6) { advance() }
                    }
                }
            }
        }
    }

    private static func closeHalfStep() {
        let half = max(tabCount / 2, 1)
        let before = ProcessSampler.renderers().count
        print("[tabs] 關掉 \(half) 個分頁（由尾開始，全部是非 active 的）…")
        for _ in 0..<half {
            controller!.debugCloseTab(index: controller!.tabCount - 1)
        }
        after(3.0) {
            sample("② 剩下 \(controller!.tabCount) 個分頁")
            let now = ProcessSampler.renderers().count
            // 關掉一半就要下降：只看「全關後回到基準」的話，從來沒有增加過也會通過。
            check("關掉一半分頁後 renderer 減少", now < before,
                  detail: "\(before) → \(now)")
            advance()
        }
    }

    private static func closeAllStep() {
        print("[tabs] 關掉所有分頁…")
        while controller!.tabCount > 0 {
            controller!.debugCloseTab(index: 0)
        }
        waitForRenderers(atMost: baselineRendererCount,
                         deadline: Date().addingTimeInterval(6)) { renderers in
            sample("③ 全關後（\(renderers.count) 個 renderer）")
            check("關閉後 renderer 進程回到基準", renderers.count <= baselineRendererCount,
                  detail: "基準 \(baselineRendererCount)，現在 \(renderers.count)")

            let footprint = ProcessSampler.totalFootprint(ProcessSampler.bundleProcesses())
            check("記憶體由高峰回落", footprint < peakFootprint,
                  detail: "高峰 \(formatBytes(peakFootprint)) → 現在 \(formatBytes(footprint))")
            advance()
        }
    }

    private static func leakCheckOpenStep() {
        print("[tabs] 洩漏檢查：再開一輪 \(tabCount) 個分頁…")
        while controller!.tabCount < tabCount {
            controller!.openNewTab()
        }
        after(6.0) {
            let renderers = ProcessSampler.renderers()
            sample("④ 第二輪 \(tabCount) 個分頁（\(renderers.count) 個 renderer）")
            check("重開一輪不會累積 renderer",
                  renderers.count <= firstRoundRendererCount + 1,
                  detail: "第一輪 \(firstRoundRendererCount)，第二輪 \(renderers.count)")
            advance()
        }
    }

    private static func leakCheckCloseStep() {
        while controller!.tabCount > 0 {
            controller!.debugCloseTab(index: 0)
        }
        waitForRenderers(atMost: baselineRendererCount,
                         deadline: Date().addingTimeInterval(6)) { renderers in
            sample("⑤ 第二輪全關後（\(renderers.count) 個 renderer）")
            check("第二輪關閉後同樣回到基準", renderers.count <= baselineRendererCount,
                  detail: "基準 \(baselineRendererCount)，現在 \(renderers.count)")
            finish()
        }
    }

    // MARK: - 量測

    private static func rendererCPU() -> UInt64 {
        ProcessSampler.renderers().reduce(UInt64(0)) { $0 + $1.cpuTime }
    }

    private static func sample(_ label: String) {
        let children = ProcessSampler.children()
        peakFootprint = max(peakFootprint, ProcessSampler.totalFootprint(ProcessSampler.bundleProcesses()))
        print("[tabs] \(label)")
        printSample(children)
    }

    private static func printSample(_ children: [ProcessSampler.Child]) {
        let all = ProcessSampler.bundleProcesses()
        let renderers = all.filter { $0.path.contains("Helper (Renderer)") }
        print("       renderer=\(renderers.count)"
              + "  全部 helper=\(all.count)"
              + "  直接子進程=\(children.count)（少報，只用來對照）"
              + "  總 footprint=\(formatBytes(ProcessSampler.totalFootprint(all)))"
              + "  分頁數=\(controller?.tabCount ?? -1)")
        // 列全部 helper（包括 GPU 與 network），不只 renderer。
        let prefix = Bundle.main.bundlePath + "/Contents/"
        for child in all.sorted(by: { $0.footprintBytes > $1.footprintBytes }) {
            // 印路徑尾部：`kind` 分不清 GPU 與 network。
            let suffix = child.path.hasPrefix(prefix)
                ? String(child.path.dropFirst(prefix.count))
                : child.kind
            print("         pid=\(child.pid)  \(formatBytes(child.footprintBytes))"
                  + "  \(suffix)")
        }
    }

    /// 等到 renderer 數目降到 `atMost`（或超時）。`CloseBrowser` 只是請求，進程不會即時退出。
    private static func waitForRenderers(atMost expected: Int, deadline: Date,
                                         _ completion: @escaping @MainActor ([ProcessSampler.Child]) -> Void) {
        let renderers = ProcessSampler.renderers()
        if renderers.count <= expected || Date() > deadline {
            completion(renderers)
            return
        }
        after(0.25) { waitForRenderers(atMost: expected, deadline: deadline, completion) }
    }

    // MARK: - 頁面探針

    private static func probe(_ expression: String, _ then: @escaping @MainActor (String) -> Void) {
        guard let surface = controller?.debugActiveCEFSurface else {
            then("")
            return
        }
        surface.debugProbe(expression) { result in
            then(result)
        }
    }

    /// 在頁面上放一個唯一標記，重新載入就會消失。
    private static func setMarker(_ then: @escaping @MainActor (String?) -> Void) {
        probe("window.__scopeMark = window.__scopeMark || ('m' + Date.now())") { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            then(trimmed.isEmpty || trimmed == "undefined" ? nil : trimmed)
        }
    }

    // MARK: - 斷言與收尾

    private static func check(_ label: String, _ passed: Bool, detail: String? = nil) {
        let suffix = detail.map { "（\($0)）" } ?? ""
        print("  \(passed ? "PASS" : "FAIL")  \(label)\(suffix)")
        if !passed {
            failures.append(label)
        }
    }

    private static func finish() {
        print("")
        if failures.isEmpty {
            print("結果：PASS（C3）")
            exit(0)
        }
        print("結果：FAIL —— \(failures.joined(separator: "、"))")
        exit(2)
    }

    // MARK: - 排程

    private static func advance() {
        guard cursor < steps.count else {
            finish()
            return
        }
        let step = steps[cursor]
        cursor += 1
        step()
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated(body)
        }
    }
}
