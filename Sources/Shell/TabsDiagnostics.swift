import AppKit
import CEFContent

/// C3 的量測台：多分頁、切換、關閉、resize、洩漏。
///
/// 為什麼這些事不能只靠肉眼：
///
/// | 要證明的事 | 肉眼會看到 | 實際要量 |
/// |---|---|---|
/// | 切換不重載 | 「好似冇 reload」 | 頁面內的 JS 變數還在不在 |
/// | 關分頁真的放掉 renderer | 「分頁消失了」 | 子進程數目回到基準 |
/// | resize 有跟隨 | 「內容變闊了」 | `document.clientWidth` 的實際數字 |
/// | 背景分頁不燒 CPU | 完全看不出 | 一段時間內 renderer 的 CPU 增量 |
/// | 開關多次不會累積 | 更加看不出 | 第二輪的 renderer 數目 vs 第一輪 |
///
/// 這個檔案只放診斷，不放產品邏輯。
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

    /// `SCOPE_TABS_TEST=N`：開 N 個分頁，跑完整個 C3 流程。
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

        // 包一層 closure 而不是直接放方法參照：`@MainActor () -> Void` 的陣列
        // 直接放 `openTabs` 這種參照，Swift 6 會當成在非隔離上下文取值而報錯。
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
            // 只有 1 個分頁在前景。若背景分頁仍在持續繪製，這個數字會明顯
            // 大於零。門檻取「半個核心」很寬鬆：這一條不是效能測試，
            // 只是「有沒有完全失控」的守衛。
            check("背景分頁沒有持續燒 CPU", seconds < 1.0,
                  detail: String(format: "%.3fs / 2s", seconds))
            advance()
        }
    }

    private static func switchWithoutReloadStep() {
        // 開完 N 個分頁之後 active 是**最後一個**。第一版沒有先切換就設標記，
        // 於是標記留在第 N 個、卻去第 1 個讀，得到一個必然失敗的 `undefined`
        // —— 那次 FAIL 是測試寫錯，不是產品壞了。
        controller!.debugActivate(index: 0)
        after(0.8) {
            setMarker { marker in
                guard let marker else {
                    check("切換不重載", false, detail: "設定標記失敗")
                    advance()
                    return
                }
                print("[tabs] 分頁 1 設定標記 → \(marker)")

                // 對照組：不切換，立刻再讀一次。
                // 如果這一步就失敗，代表「讀不到」與「切換會重載」無關 ——
                // 是探針本身的問題。沒有這個對照，兩種原因長得一模一樣。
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
                        // 驗的是「隱藏中的分頁也會被 resize」。若只在顯示時才設
                        // frame，切回來那一瞬間會是舊尺寸然後才被修正 —— 會閃一下。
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
            // 關掉一半分頁，renderer 數目一定要下降。這一條是「renderer 數目
            // 隨分頁開關增減」的直接證據 —— 之前只看「全關後回到基準」，
            // 那條在「從來沒有真的增加過」的情況下也會 pass。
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
        // 列「全部 helper」而不是「子進程」：後者只含 renderer，看它會以為
        // GPU 與 network 不存在 —— 而這兩個也是實打實的記憶體。
        let prefix = Bundle.main.bundlePath + "/Contents/"
        for child in all.sorted(by: { $0.footprintBytes > $1.footprintBytes }) {
            // 印路徑的尾部而不是 kind：`kind` 由檔名推出來，同一個 app 的
            // 不同進程可能看起來一樣，分不清誰是 GPU、誰是 network。
            let suffix = child.path.hasPrefix(prefix)
                ? String(child.path.dropFirst(prefix.count))
                : child.kind
            print("         pid=\(child.pid)  \(formatBytes(child.footprintBytes))"
                  + "  \(suffix)")
        }
    }

    /// 等到 renderer 數目降到 `atMost`（或超時）。
    ///
    /// 關閉是非同步的：`CloseBrowser` 只是請求，要等 `OnBeforeClose`。
    /// 「關完之後即刻數」一定會數到還沒死掉的進程 —— 那是量測錯誤。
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

    /// 在新分頁頁面上放一個唯一標記。如果頁面被重新載入，它會消失。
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
