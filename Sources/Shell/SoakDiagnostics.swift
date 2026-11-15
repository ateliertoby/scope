import AppKit
import CEFContent
import Foundation

/// C5：長時間 soak、啟動與記憶體量測。
///
/// 為什麼 soak 需要專門的工具，而不是「開著 30 分鐘看看」：
///
/// | 要證明的事 | 肉眼會看到 | 實際要量 |
/// |---|---|---|
/// | 沒有 crash | 有的話 app 會消失 | main 進程活著 + 沒有新 crash report |
/// | 沒有 renderer 崩潰 | **完全看不出**（CEF 自己顯示 Aw, Snap!） | `OnRenderProcessTerminated` 計數 |
/// | 沒有卡死 | 「好似慢了」 | 主執行緒心跳有沒有停 |
/// | 沒有記憶體泄漏 | 30 分鐘內看不出 | footprint 的時間序列與趨勢 |
/// | 10 個網站真的載入了 | 只有正在看的那個 | 每個分頁的 title / url / isLoading |
///
/// 報告即時寫入檔案（每次取樣都覆寫整份），所以**即使中途崩潰也留有最後一刻的
/// 數據** —— 這一點比事後整理重要，因為崩潰的現場只有那一次。
///
/// 環境變數：
/// - `SCOPE_SOAK_MINUTES=30`：soak 時長（分鐘，可以是小數）
/// - `SCOPE_SOAK_CYCLE=25`：每幾秒切換一次分頁
/// - `SCOPE_SOAK_SAMPLE=15`：每幾秒取樣一次
/// - `SCOPE_SOAK_REPORT=/path`：報告檔（預設 `/tmp/scope-soak/report.txt`）
/// - `SCOPE_SOAK_TIMEOUT=90`：所有分頁完成載入的上限（秒）
/// - `SCOPE_MEM_TEST=1`：只做單一分頁的記憶體量測（不 soak）
@MainActor
enum SoakDiagnostics {

    /// 10 個真實網站。刻意混合靜態／動態、純文字／大量資源：
    /// 全部挑同一類（例如 10 個靜態頁）就測不到 compositor 與計時器的行為。
    static let sites: [String] = [
        "https://example.com/",
        "https://en.wikipedia.org/wiki/Web_browser",
        "https://news.ycombinator.com/",
        "https://www.python.org/",
        "https://developer.mozilla.org/en-US/docs/Web/HTTP",
        "https://www.apple.com/",
        "https://github.com/",
        "https://www.bbc.com/news",
        "https://kernel.org/",
        "https://www.sqlite.org/index.html",
    ]

    static func scheduleIfRequested() {
        let environment = ProcessInfo.processInfo.environment

        if environment["SCOPE_MEM_TEST"] != nil {
            MemoryProbe.start(environment)
            return
        }

        // `SCOPE_IDLE_PROBE=<秒>`：閒置探針（C5 用來量觀測層自己的成本）。
        if let seconds = environment["SCOPE_IDLE_PROBE"].flatMap(Double.init), seconds > 0 {
            IdleProbe.start(environment, seconds: seconds)
            return
        }

        guard let minutes = environment["SCOPE_SOAK_MINUTES"].flatMap(Double.init),
              minutes > 0 else {
            return
        }
        SoakRun(environment: environment, minutes: minutes).start()
    }
}

// MARK: - 執行緒之間共用的小狀態

/// 取樣結果需要由主執行緒寫入、由背景看門狗讀取。
///
/// `@unchecked Sendable` + `NSLock` 是刻意的：這些是純量與字串，不是模型物件；
/// 用 actor 會令看門狗（必須能在主執行緒卡住時仍然運行）無法工作 —— 那正是它
/// 存在的理由。
final class SoakSharedState: @unchecked Sendable {

    private let lock = NSLock()
    private var lines: [String] = []
    private var lastHeartbeat = Date()
    private var stallCount = 0
    private let path: String

    init(path: String) {
        self.path = path
    }

    func heartbeat() {
        lock.lock()
        lastHeartbeat = Date()
        lock.unlock()
    }

    func secondsSinceHeartbeat() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(lastHeartbeat)
    }

    /// 記一次卡頓。回傳目前累計次數。
    func recordStall(_ seconds: Double) -> Int {
        lock.lock()
        stallCount += 1
        let count = stallCount
        lock.unlock()
        append("  ⚠️ 主執行緒 \(String(format: "%.1f", seconds))s 沒有心跳（疑似卡住，累計 \(count) 次）")
        return count
    }

    func stallTotal() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return stallCount
    }

    /// 追加一行並**立即整份寫回檔案**。
    ///
    /// 每次覆寫整份檔案（而不是 append）是為了讓檔案永遠是完整的：append 到一半
    /// 被砍掉會留下半行，而那半行正好是最後一刻的數據。
    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        let snapshot = lines.joined(separator: "\n") + "\n"
        lock.unlock()
        try? snapshot.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func setHeader(_ header: [String]) {
        lock.lock()
        lines = header
        let snapshot = lines.joined(separator: "\n") + "\n"
        lock.unlock()
        try? snapshot.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - soak

@MainActor
private final class SoakRun {

    private let environment: [String: String]
    private let minutes: Double
    private let reportPath: String
    private let cycle: Double
    private let sampleInterval: Double
    private let loadTimeout: Double

    private var controller: BrowserWindowController?
    private var window: NSWindow?

    private var shared: SoakSharedState!
    private var startTime = Date()
    private var sampleTimer: Timer?
    private var rotateTimer: Timer?
    private var endTimer: Timer?
    private var watchdog: DispatchSourceTimer?

    private var sampleIndex = 0
    private var expectedSamples = 0
    private var activeIndex = 0
    private var cycles = 0

    /// CPU 百分比用增量算，所以要有上一次的累計值。
    private var previousCPUTime: UInt64 = 0
    private var previousSampleTime = Date()

    private var firstFootprint: UInt64 = 0
    private var baselineFootprint: UInt64 = 0
    private var peakFootprint: UInt64 = 0
    private var lastFootprint: UInt64 = 0
    private var lastRendererCount = 0
    private var lastHelperCount = 0
    private var lastMainFootprint: UInt64 = 0

    /// 這次 soak 有沒有開休眠（`SCOPE_SOAK_HIB=1`）。
    ///
    /// 開了之後**三件事都不一樣**：footprint 會大幅震盪（九個分頁醒著與
    /// 睡著相差一整個 renderer 農場）、「網站載入 10/10」只在開始那一刻
    /// 有意義、而「記憶體有沒有泄漏」要用峰值對比早期窗口的最高一格，
    /// 而不是用最後一格。三件都寫在 `sample()` 與 `finish()` 裡。
    private let hibernationMode: Bool
    /// 早期窗口內的最高一格（休眠模式的基線）。
    private var baselineWindowMax: UInt64 = 0
    /// 取過幾次「前台不是引擎」的樣本（休眠誤判的第一條獨立證據）。
    private var activeNotEngineSamples = 0
    /// 連續幾次見到「前台不是引擎」。
    private var activeNotEngineStreak = 0

    private var crashReportsBefore = 0
    private var openStartedAt = Date()
    private var baselineElapsed: Double = 0
    private var siteStatus: [(url: String, title: String, loaded: Bool, readyState: String)] = []

    /// 每次取樣的整機 CPU %（全部本 app 的進程合計）。
    ///
    /// 為什麼要留全部樣本而不是只在總結時讀一個瞬時值：C5 要答的是
    /// 「觀測層有沒有令瀏覽變慢」，而這個問題只有**分佈**答得到 ——
    /// 兩個瞬時值比出來的差距，大部份是「剛好有人在載入」而不是觀測層。
    private var cpuSamples: [Double] = []

    init(environment: [String: String], minutes: Double) {
        self.environment = environment
        self.minutes = minutes
        self.reportPath = environment["SCOPE_SOAK_REPORT"] ?? "/tmp/scope-soak/report.txt"
        self.cycle = environment["SCOPE_SOAK_CYCLE"].flatMap(Double.init) ?? 25
        self.sampleInterval = environment["SCOPE_SOAK_SAMPLE"].flatMap(Double.init) ?? 15
        self.loadTimeout = environment["SCOPE_SOAK_TIMEOUT"].flatMap(Double.init) ?? 90
        self.hibernationMode = environment["SCOPE_SOAK_HIB"] == "1"
    }

    // MARK: 入口

    func start() {
        try? FileManager.default.createDirectory(
            atPath: (reportPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)

        shared = SoakSharedState(path: reportPath)
        shared.setHeader([
            "== Scope soak ==",
            "開始：\(ISO8601DateFormatter().string(from: Date()))",
            String(format: "計劃：%.1f 分鐘 / %d 個網站 / 每 %.0fs 切換 / 每 %.0fs 取樣",
                   minutes, SoakDiagnostics.sites.count, cycle, sampleInterval),
            "報告：\(reportPath)",
            // 這一行看似多餘，但一份沒有寫明條件的 soak 報告，兩天後
            // 完全無法與另一份比較 —— 而 C5 的全部結論都建立在可比性上。
            "觀測層：\(environment["SCOPE_OBS_OFF"] != nil ? "關（SCOPE_OBS_OFF=1）" : "開")",
            "休眠：" + (hibernationMode
                       ? "開（SCOPE_SOAK_HIB=1，門檻 "
                         + String(format: "%.0fs", environment["SCOPE_HIB_AFTER"].flatMap(Double.init) ?? 60)
                         + "）"
                       : "關（SCOPE_HIB_OFF=1）"),
            "",
        ])

        crashReportsBefore = Self.crashReportCount()
        waitForWindow(attempt: 0)
    }

    private func waitForWindow(attempt: Int) {
        guard attempt < 150 else {
            shared.append("失敗：等不到可用的視窗")
            print("[soak] 等不到視窗")
            exit(2)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first,
                    let window = controller.window,
                    window.isVisible,
                    let surface = controller.debugActiveCEFSurface,
                    surface.isBrowserCreated
                else {
                    self.waitForWindow(attempt: attempt + 1)
                    return
                }
                self.controller = controller
                self.window = window
                self.openSites()
            }
        }
    }

    // MARK: 開網站

    private func openSites() {
        guard let controller else { return }
        print("[soak] 載入 \(SoakDiagnostics.sites.count) 個真實網站…")
        shared.append("載入 \(SoakDiagnostics.sites.count) 個網站…")
        openStartedAt = Date()

        // 第一個分頁已經存在（about:blank），直接導航；其餘開新分頁。
        if let first = SoakDiagnostics.sites.first, let url = URL(string: first) {
            controller.debugActiveSurface?.load(url)
        }
        for raw in SoakDiagnostics.sites.dropFirst() {
            guard let url = URL(string: raw) else { continue }
            controller.openNewTab(url: url)
        }

        activeIndex = 0
        waitForLoads(deadline: Date().addingTimeInterval(loadTimeout))
    }

    /// 等所有分頁完成載入。
    ///
    /// **不可以只看 `isLoading == false`。** 剛開的分頁 `isLoading` 本來就是
    /// false（請求都未開始），所以第一版在 0 秒就得出「10/10 已載入」——
    /// 一個完全錯、但看起來很合理的結果。所以：
    ///   1. 至少等 3 秒，才信「全部 loading 結束」
    ///   2. 之後逐個分頁用 JS 讀 `document.readyState` 與 `location.href`
    ///      （`isLoading` 分不出「載完」與「失敗」，`readyState` 分得出）
    private func waitForLoads(deadline: Date) {
        guard let controller else { return }
        let pending = controller.debugTabs.filter(\.isLoading).count
        let waited = Date().timeIntervalSince(openStartedAt)

        if (pending == 0 && waited >= 3) || Date() > deadline {
            probeAllTabs()
            return
        }

        after(0.5) { self.waitForLoads(deadline: deadline) }
    }

    /// 逐個分頁問 renderer：`readyState|location.href`。
    ///
    /// 序列而不是並行：`probeJavaScript` 靠 `console.log` 回話，一次問 10 個
    /// 會令輸出交錯難讀；而這一步只做一次，慢一兩秒不影響結果。
    private func probeAllTabs() {
        guard let controller else { return }
        let surfaces = controller.debugCEFSurfaces
        let tabs = controller.debugTabs
        guard surfaces.count == tabs.count, !surfaces.isEmpty else {
            finishLoadReport([])
            return
        }

        var results: [(title: String, url: String, ready: String)] = []

        func step(_ index: Int) {
            guard index < surfaces.count else {
                finishLoadReport(results)
                return
            }
            surfaces[index].debugProbe("document.readyState + '|' + location.href") { value in
                results.append((title: tabs[index].title,
                                url: tabs[index].url,
                                ready: value))
                step(index + 1)
            }
        }
        step(0)
    }

    private func finishLoadReport(_ results: [(title: String, url: String, ready: String)]) {
        siteStatus = results.map { item in
            let parts = item.ready.split(separator: "|", maxSplits: 1).map(String.init)
            let state = parts.first ?? "?"
            let href = parts.count > 1 ? parts[1] : ""
            let loaded = (state == "complete" || state == "interactive")
                && !href.isEmpty && href != "about:blank"
            return (url: item.url, title: item.title, loaded: loaded, readyState: state)
        }

        let loadedCount = siteStatus.filter(\.loaded).count
        shared.append("分頁載入：\(loadedCount)/\(siteStatus.count) readyState 正常"
                      + String(format: "（等了 %.0fs）", Date().timeIntervalSince(openStartedAt)))
        for site in siteStatus {
            shared.append("   \(site.loaded ? "✓" : "✗") [\(site.readyState)] "
                          + "\(site.title.prefix(36)) — \(site.url)")
        }
        shared.append("")
        print("[soak] 載入完成：\(loadedCount)/\(siteStatus.count)")
        beginSampling()
    }

    // MARK: 取樣

    private func beginSampling() {
        startTime = Date()
        expectedSamples = Int(minutes * 60 / sampleInterval) + 1
        previousSampleTime = startTime
        let processes = ProcessSampler.bundleProcesses()
        previousCPUTime = processes.reduce(0) { $0 + $1.cpuTime }
            + ProcessSampler.ownFootprint().cpuTime

        sample(reason: "00 起始")
        firstFootprint = lastFootprint

        sampleTimer = Timer.scheduledTimer(withTimeInterval: sampleInterval, repeats: true) { _ in
            MainActor.assumeIsolated { self.sample(reason: nil) }
        }
        rotateTimer = Timer.scheduledTimer(withTimeInterval: cycle, repeats: true) { _ in
            MainActor.assumeIsolated { self.rotate() }
        }
        endTimer = Timer.scheduledTimer(withTimeInterval: minutes * 60, repeats: false) { _ in
            MainActor.assumeIsolated { self.finish() }
        }
        startWatchdog()

        print("[soak] 開始計時：\(minutes) 分鐘")
    }

    /// 主執行緒心跳。看門狗跑在背景隊列，所以主執行緒卡住時它仍然活著 ——
    /// 「app 沒有 crash 但已經不能動」是 soak 必須抓到的一種失敗。
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let threshold = max(sampleInterval * 2, 20)
        // 明確用區域常數捕捉：`[shared]` 這種寫法在 Swift 6 會變成捕捉 self
        // 的屬性，而 `DispatchSource` 的 handler 是 @Sendable —— 那會編不過。
        let state = shared!
        timer.schedule(deadline: .now() + threshold, repeating: 2)

        // **一定要標明 `@Sendable`。** 這個 method 是 `@MainActor`，而在
        // actor 隔離的上下文裡建立的非 Sendable closure 會**繼承**該隔離。
        // 於是 handler 形式上是 MainActor，實際在背景隊列執行 —— 編譯器不會
        // 阻止，但 Swift 6 runtime 每次呼叫都會印：
        //   warning: data race detected: @MainActor function ... was not called on the main thread
        // 實測在 48 秒的短跑裡就印了 15 次（每 2 秒一次）。
        // 加 `@Sendable` 之後它才是真正的 nonisolated 閉包。
        let handler: @Sendable () -> Void = {
            let gap = state.secondsSinceHeartbeat()
            if gap > threshold {
                _ = state.recordStall(gap)
                // 心跳歸零，避免同一次卡頓每 2 秒被記一次。
                state.heartbeat()
            }
        }
        timer.setEventHandler(handler: handler)
        timer.resume()
        watchdog = timer
    }

    private func sample(reason: String?) {
        guard let controller else { return }
        shared.heartbeat()

        let processes = ProcessSampler.bundleProcesses()
        let own = ProcessSampler.ownFootprint()
        let totalCPU = processes.reduce(0) { $0 + $1.cpuTime } + own.cpuTime
        let wall = Date().timeIntervalSince(previousSampleTime)
        let cpuDelta = totalCPU >= previousCPUTime ? totalCPU - previousCPUTime : 0
        previousCPUTime = totalCPU
        previousSampleTime = Date()

        let renderers = processes.filter { $0.path.contains("Helper (Renderer)") }.count
        let footprint = ProcessSampler.totalFootprint(processes) + own.footprint
        let elapsed = Date().timeIntervalSince(startTime)

        sampleIndex += 1
        lastFootprint = footprint
        lastRendererCount = renderers
        lastHelperCount = processes.count
        lastMainFootprint = own.footprint
        peakFootprint = max(peakFootprint, footprint)

        // 5 分鐘之後才當作「穩定基線」：前幾分鐘瀏覽器仍在建快取、開連線，
        // 用第一秒的數字去判斷泄漏，所有東西都會「泄漏」。
        if baselineFootprint == 0, elapsed >= min(300, minutes * 60 / 6) {
            baselineFootprint = footprint
            baselineElapsed = elapsed
        }

        // 休眠模式：同一個早期窗口，但取**最高**一格。
        //
        // 為甚麼不是單一格：開了休眠之後 footprint 每幾十秒就大幅震盪
        // （九個分頁睡著 → 醒一個 → 再睡回去），隨手取一格得到的是「剛好
        // 那一刻有幾個 renderer」。峰值對比的對象也必須是同類的「最多
        // renderer」狀態，即早期窗口內的最高一格。
        if hibernationMode, elapsed <= min(300, minutes * 60 / 6) {
            if footprint > baselineWindowMax {
                baselineWindowMax = footprint
                baselineElapsed = elapsed
            }
        }

        let hibernated = controller.debugHibernatedCount
        let engines = controller.debugRealSurfaceCount
        // 「前台不是引擎」：休眠誤判的第一條獨立證據。
        //
        // **要排除正在還原那一刻。** 還原的第一幀是 snapshot 那一層，那時
        // 前台分頁「不是引擎」是**正確**的（C4 的設計就是這樣），而一次還原
        // 只要 40–200ms。所以：正在飛的就跳過，而且要連續兩次取樣都見到
        // 才算一次 —— 一次 15 秒的取樣剛好撞進兩次還原的中間，機率極低。
        if hibernationMode {
            let active = controller.debugTabs.first(where: \.isActive)
            let waking = active.map { controller.debugPendingWakeIDs.contains($0.id) } ?? false
            if !waking, controller.debugActiveCEFSurface?.isBrowserCreated != true {
                activeNotEngineStreak += 1
                if activeNotEngineStreak >= 2 { activeNotEngineSamples += 1 }
            } else {
                activeNotEngineStreak = 0
            }
        }

        // `wall` 太短就不要算百分比：結束取樣與上一個樣本可能只差 20ms，
        // 除以極小的分母會得出「124% CPU」這種看起來像 bug 的數字（實測見過）。
        let cpuPercent = wall > 0.5 ? Double(cpuDelta) / 1e9 / wall * 100 : 0
        // 只在有真實時間窗時記錄。第一個樣本的 `wall` 可能是 20ms，那時的
        // 百分比是除出來的噪音（實測見過 124%），放進中位數會污染整個分佈。
        if wall > 0.5 {
            cpuSamples.append(cpuPercent)
        }
        // 不用 `String(format:)` 拼 `%@`：`formatBytes` 回 Swift String，
        // 而 `%@` 的寬度修飾在不同平台上行為不一致。直接插值最穩。
        let line = "t=" + String(format: "%5.0fs", elapsed)
            + " 分頁=\(String(format: "%2d", controller.tabCount))"
            + (hibernationMode
               ? " 休眠=\(String(format: "%2d", hibernated)) 引擎=\(String(format: "%2d", engines))"
               : "")
            + " renderer=\(String(format: "%2d", renderers))"
            + " helper=\(String(format: "%2d", processes.count))"
            + " 總mem=\(formatBytes(footprint))"
            + " 主進程=\(formatBytes(own.footprint))"
            + " CPU=" + String(format: "%5.1f%%", cpuPercent)
            + " 終止=\(CEFEngine.rendererTerminations)"
            + (reason.map { "  ← \($0)" } ?? "")
        shared.append(line)

        if reason != nil || sampleIndex % 8 == 0 {
            print("[soak] \(line)")
        }
    }

    // MARK: 輪換

    private func rotate() {
        guard let controller, controller.tabCount > 0 else { return }
        activeIndex = (activeIndex + 1) % controller.tabCount
        controller.debugActivate(index: activeIndex)

        if activeIndex == 0 {
            // 每完成一輪（10 個分頁各看過一次）就重新載入當前頁，
            // 令 soak 不只是「靜態開著」—— 有導航、有網絡、有新的 renderer 工作。
            cycles += 1
            controller.debugActiveSurface?.reload()
            shared.append("  ↻ 第 \(cycles) 輪完成，重新載入第 1 個分頁")
        }
    }

    // MARK: 收尾

    private func finish() {
        sampleTimer?.invalidate()
        rotateTimer?.invalidate()
        endTimer?.invalidate()
        watchdog?.cancel()
        watchdog = nil

        sample(reason: "結束")
        let elapsed = Date().timeIntervalSince(startTime)
        let crashReportsAfter = Self.crashReportCount()
        let newCrashes = max(0, crashReportsAfter - crashReportsBefore)
        let terminations = CEFEngine.rendererTerminations
        let stalls = shared.stallTotal()
        let loadedSites = siteStatus.filter(\.loaded).count

        let growth: Double
        if hibernationMode {
            // 休眠模式：峰值對早期窗口最高一格。最後一格是「剛好幾個
            // renderer 醒著」，它與「有沒有泄漏」無關（見 `sample()`）。
            growth = baselineWindowMax > 0
                ? (Double(peakFootprint) - Double(baselineWindowMax))
                    / Double(baselineWindowMax) * 100
                : 0
        } else if baselineFootprint > 0 {
            growth = (Double(lastFootprint) - Double(baselineFootprint))
                / Double(baselineFootprint) * 100
        } else {
            growth = 0
        }

        let hib = controller?.debugHibernationStats
        let wake = controller?.debugWakeOutcomes
        let activeHibernations = controller?.debugActiveHibernationCount ?? 0
        let dormantTabs = controller?.debugHibernatedStates ?? []
        let tabs = controller?.debugTabs ?? []
        // 「分頁仍然在原本的網址」：休眠不會改網址，醒來會重新導航到同一個。
        // 任何一個分頁跑去了 about:blank，就是「使用者失去了那一頁」。
        let strayURLs = tabs.filter { tab in
            tab.url.isEmpty || tab.url == "about:blank"
        }.count
        let missingSnapshots = dormantTabs.filter { $0.snapshot == nil }.count

        var lines = [
            "",
            "== 總結 ==",
            String(format: "時長 %.2f 分鐘（取樣 %d 次 / 預期 %d）",
                   elapsed / 60, sampleIndex, expectedSamples),
            "分頁 \(controller?.tabCount ?? 0)（開始 10）；"
                + "renderer \(lastRendererCount)、helper \(lastHelperCount)",
            "記憶體 起始 \(formatBytes(firstFootprint)) → 結束 \(formatBytes(lastFootprint))"
                + "（峰值 \(formatBytes(peakFootprint))，"
                + String(format: "%.0fs 基線 ", baselineElapsed)
                + (hibernationMode ? "\(formatBytes(baselineWindowMax))" : "\(formatBytes(baselineFootprint))")
                + String(format: "，變化 %+.1f%%）", growth),
            "主進程 footprint \(formatBytes(lastMainFootprint))",
            "renderer 非正常結束 \(terminations) 次",
            "主執行緒卡頓 \(stalls) 次",
            "新 crash report \(newCrashes) 份",
            "網站載入 \(loadedSites)/\(siteStatus.count)",
        ]

        if hibernationMode, let hib, let wake {
            lines.append("休眠 掃描 \(hib.scans) 次、休眠 \(hib.hibernated) 次、失敗 \(hib.failed) 次、"
                         + "無回應 \(hib.unresponsive) 次、同時最多 \(hib.maxConcurrent) 個")
            lines.append("還原 成功 \(wake.shown) 次、放手 \(wake.abandoned) 次"
                         + (wake.lastReason.map { "（最後原因：\($0)）" } ?? ""))
            lines.append("結束時 休眠 \(controller?.debugHibernatedCount ?? 0) 個、"
                         + "引擎 \(controller?.debugRealSurfaceCount ?? 0) 個")
            lines.append("前台分頁被休眠 \(activeHibernations) 次；"
                         + "取樣見到「前台不是引擎」\(activeNotEngineSamples) 次")
            lines.append("網址跑掉的分頁 \(strayURLs) 個；休眠分頁冇快照 \(missingSnapshots) 個")
        }

        // CPU 分佈。這一段是 C5 的「觀測層有沒有拖慢」的證據來源：
        // 同一個 soak、同一個網站清單，只差 `SCOPE_OBS_OFF` 一個開關。
        let sortedCPU = cpuSamples.sorted()
        let cpuMedian = sortedCPU.isEmpty ? 0 : sortedCPU[sortedCPU.count / 2]
        let cpuMean = sortedCPU.isEmpty ? 0 : sortedCPU.reduce(0, +) / Double(sortedCPU.count)
        let cpuMax = sortedCPU.last ?? 0
        lines.append(String(format: "CPU（整機 %%）：中位 %.2f／平均 %.2f／最大 %.2f（%d 個樣本）",
                            cpuMedian, cpuMean, cpuMax, sortedCPU.count))

        let observationOff = ProcessInfo.processInfo.environment["SCOPE_OBS_OFF"] != nil
        let cost = ObservationSampler.shared.current().cost
        // 三段成本分開列。soak 的整機 CPU 裡，觀測層只是其中一小塊 ——
        // 但這一塊正是 C5 要交代的，所以要能單獨讀出來。
        let feedResourceMS = controller?.debugObservationFeed.resourceMeanMilliseconds ?? 0
        let feedNetworkMS = controller?.debugObservationFeed.networkMeanMilliseconds ?? 0
        if observationOff {
            lines.append("觀測層：關（SCOPE_OBS_OFF=1）")
        } else {
            lines.append(String(format: "觀測層：開（取樣 %.2fms／資源 %.2fms／網路 %.2fms"
                                + " = 每秒 %.1fms ≈ %.2f%% 一個核心）",
                                cost.averageMilliseconds, feedResourceMS, feedNetworkMS,
                                cost.averageMilliseconds + feedResourceMS + feedNetworkMS,
                                (cost.averageMilliseconds + feedResourceMS + feedNetworkMS) / 10))
        }

        // 兩行機器可讀的鍵值：`scripts/soak-ab.sh` 用它做 A/B。人看的資訊在上面，
        // 這一行只服務對照腳本 —— 混在一起會令上面的句子愈來愈難讀。
        lines.append(String(format: "AB cpu median=%.2f mean=%.2f max=%.2f samples=%d",
                            cpuMedian, cpuMean, cpuMax, sortedCPU.count))
        if observationOff {
            lines.append("AB obs off")
        } else {
            lines.append(String(format: "AB obs on ticks=%d sample_median_ms=%.2f sample_mean_ms=%.2f",
                                cost.samples, cost.medianMilliseconds, cost.averageMilliseconds))
        }

        // 判定。每一條都對應一個「肉眼看不到」的失敗模式。
        var failures: [String] = []
        if sampleIndex < Int(Double(expectedSamples) * 0.8) {
            failures.append("取樣數不足（\(sampleIndex)/\(expectedSamples)）")
        }
        if terminations > 0 {
            failures.append("renderer 崩潰 \(terminations) 次")
        }
        if stalls > 0 {
            failures.append("主執行緒卡頓 \(stalls) 次")
        }
        if newCrashes > 0 {
            failures.append("新增 crash report \(newCrashes) 份")
        }
        if growth > 35 {
            failures.append(String(format: "記憶體增長 %.1f%%（門檻 35%%）", growth))
        }
        if (controller?.tabCount ?? 0) != 10 {
            failures.append("分頁數變成 \(controller?.tabCount ?? 0)（應為 10）")
        }
        if loadedSites < 7 {
            failures.append("只有 \(loadedSites)/10 個網站載入成功")
        }

        // 休眠模式的四條。**第一條是空集合對照**：如果整場 soak 一次休眠
        // 都沒有發生，「誤休眠 0 次」就只是「什麼都沒有發生」，而兩者在
        // 一個只看後者的斷言裡長得一模一樣（C6 的第 5 條發現）。
        if hibernationMode {
            if (hib?.hibernated ?? 0) < 10 {
                failures.append("休眠循環沒有真的發生（\(hib?.hibernated ?? 0) 次，期望 ≥ 10）")
            }
            if activeHibernations > 0 {
                failures.append("前台分頁被休眠 \(activeHibernations) 次")
            }
            if activeNotEngineSamples > 0 {
                failures.append("取樣見到「前台不是引擎」\(activeNotEngineSamples) 次")
            }
            if (wake?.abandoned ?? 0) > 0 {
                failures.append("還原放手 \(wake?.abandoned ?? 0) 次"
                                + (wake?.lastReason.map { "（\($0)）" } ?? ""))
            }
            if strayURLs > 0 {
                failures.append("\(strayURLs) 個分頁跑去了空白頁")
            }
            if missingSnapshots > 0 {
                failures.append("\(missingSnapshots) 個休眠分頁冇快照")
            }
            if controller?.debugActiveCEFSurface?.isBrowserCreated != true {
                failures.append("結束時前台分頁不是引擎")
            }
        }

        lines.append("")
        if failures.isEmpty {
            lines.append("結果：PASS")
        } else {
            lines.append("結果：FAIL — \(failures.joined(separator: "；"))")
        }

        for line in lines {
            shared.append(line)
            print("[soak] \(line)")
        }

        if failures.isEmpty {
            // 走正常的退出流程：這裡同時測「帶著 10 個已載入網站 quit」，
            // 那是 C1 修過的那條路，值得每次 soak 都再走一次。
            print("[soak] PASS，走正常退出流程")
            NSApp.terminate(nil)
        } else {
            print("[soak] FAIL")
            exit(2)
        }
    }

    static func crashReportCount() -> Int {
        let dir = ("~/Library/Logs/DiagnosticReports" as NSString).expandingTildeInPath
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasPrefix("Scope-") && $0.hasSuffix(".ips") }.count
    }
}

// MARK: - 閒置探針（觀測層自己的成本）

/// `SCOPE_IDLE_PROBE=<秒>`：一個空白分頁、不做任何事，量整機 CPU。
///
/// **為什麼要另開一個模式**：用 soak 的 A/B（10 個真實網站）直接比 ON／OFF
/// 是不行的 —— 每次載入的頁面內容都不同（廣告、追蹤、跨站 iframe），實測兩臂
/// 可以是 19 與 18 個 renderer。多出的那一個進程本身就要 CPU，而它與觀測層
/// 完全無關。於是差值裡混進了內容差異（實測 8.2pp），而觀測層自己的成本是
/// 0.2% 等級 —— 兩者相差 40 倍，任何「結論」都只是在描述網頁而不是觀測層。
///
/// 閒置探針把內容固定成一個內建新分頁（不碰網絡），於是兩臂唯一的分別就是
/// `SCOPE_OBS_OFF`。**這是唯一能把「觀測層的成本」從「網頁的成本」分出來的量法。**
@MainActor
private enum IdleProbe {

    /// 取樣間隔。5 秒足夠長到 CPU 時間差有意義，短到 60 秒內有 12 個樣本。
    private static let interval: Double = 5

    static func start(_ environment: [String: String], seconds: Double) {
        let path = environment["SCOPE_SOAK_REPORT"] ?? "/tmp/scope-soak/idle.txt"
        let shared = SoakSharedState(path: path)
        let observationOff = environment["SCOPE_OBS_OFF"] != nil
        shared.setHeader([
            "== Scope 閒置探針 ==",
            "開始：\(ISO8601DateFormatter().string(from: Date()))",
            String(format: "計劃：%.0f 秒、每 %.0fs 取樣、1 個內建新分頁", seconds, interval),
            "觀測層：\(observationOff ? "關（SCOPE_OBS_OFF=1）" : "開")",
            "",
        ])

        waitForWindow(attempt: 0) {
            // 等一拍：新分頁頁面載入 + 首次繪製。
            after(3.0) {
                // 第一個樣本只建立基準，不計入分佈。
                var previous = cpuTime()
                var previousTime = Date()
                var samples: [Double] = []
                let total = Int(seconds / interval)

                // 區域函式不繼承外層 closure 的 actor 隔離（同 ReportExport 的
                // `finish`）—— 少了 `@MainActor`，`after()` 與 `interval` 都會
                // 被當成 nonisolated 而編不過。
                @MainActor func tick(_ index: Int) {
                    guard index <= total else {
                        finish(shared, samples: samples, observationOff: observationOff,
                               path: path, seconds: seconds)
                        return
                    }
                    after(interval) {
                        let now = cpuTime()
                        let wall = Date().timeIntervalSince(previousTime)
                        let delta = now >= previous ? now - previous : 0
                        previous = now
                        previousTime = Date()
                        let percent = wall > 0.5 ? Double(delta) / 1e9 / wall * 100 : 0
                        if wall > 0.5 {
                            samples.append(percent)
                            shared.append(String(format: "t=%3.0fs CPU=%.2f%%",
                                                 Double(index) * interval, percent))
                            print(String(format: "[idle] t=%3.0fs CPU=%.2f%%",
                                         Double(index) * interval, percent))
                        }
                        tick(index + 1)
                    }
                }
                tick(1)
            }
        }
    }

    private static func waitForWindow(attempt: Int, _ body: @escaping @MainActor () -> Void) {
        guard attempt < 150 else {
            print("[idle] 等不到可用的視窗")
            exit(2)
        }
        after(0.2) {
            guard let controller = NSApp.windows
                .compactMap({ $0.windowController as? BrowserWindowController })
                .first,
                controller.window?.isVisible == true,
                let surface = controller.debugActiveCEFSurface,
                surface.isBrowserCreated
            else {
                waitForWindow(attempt: attempt + 1, body)
                return
            }
            body()
        }
    }

    /// 全部本 app 進程的累計 CPU 時間（奈秒）。與 soak 用同一個來源，
    /// 這樣兩個模式的數字才可以直接比較。
    private static func cpuTime() -> UInt64 {
        let processes = ProcessSampler.bundleProcesses()
        return processes.reduce(0) { $0 + $1.cpuTime } + ProcessSampler.ownFootprint().cpuTime
    }

    private static func finish(_ shared: SoakSharedState,
                               samples: [Double],
                               observationOff: Bool,
                               path: String,
                               seconds: Double) {
        guard samples.count >= 4 else {
            shared.append("結果：FAIL — 樣本不足（\(samples.count)）")
            print("[idle] 樣本不足：\(samples.count)")
            exit(2)
        }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        let maxValue = sorted.last ?? 0
        let cost = ObservationSampler.shared.current().cost

        var lines = [
            "",
            "== 總結 ==",
            String(format: "時長 %.0f 秒、樣本 %d 個", seconds, samples.count),
            String(format: "CPU（整機 %%）：中位 %.2f／平均 %.2f／最大 %.2f", median, mean, maxValue),
        ]
        if observationOff {
            lines.append("觀測層：關（SCOPE_OBS_OFF=1）")
        } else {
            // 三段分開列：取樣（背景隊列）／資源歸因／網路報告（兩者都在主執行緒）。
            // 「合計」換算成「一個核心的百分比」—— 那個數字才可以與觀測到的
            // CPU 差值直接對照，而不是各自猜。
            let feed = NSApp.windows
                .compactMap { $0.windowController as? BrowserWindowController }
                .first?.debugObservationFeed
            let resourceMS = feed?.resourceMeanMilliseconds ?? 0
            let networkMS = feed?.networkMeanMilliseconds ?? 0
            let totalMS = cost.averageMilliseconds + resourceMS + networkMS
            lines.append(String(format: "觀測層：開（取樣 %.2fms／資源 %.2fms／網路 %.2fms"
                                + " = 每秒 %.1fms ≈ %.2f%% 一個核心）",
                                cost.averageMilliseconds, resourceMS, networkMS,
                                totalMS, totalMS / 10))
        }
        lines.append(String(format: "AB cpu median=%.2f mean=%.2f max=%.2f samples=%d",
                            median, mean, maxValue, samples.count))
        if observationOff {
            lines.append("AB obs off")
        } else {
            lines.append(String(format: "AB obs on ticks=%d sample_median_ms=%.2f sample_mean_ms=%.2f",
                                cost.samples, cost.medianMilliseconds, cost.averageMilliseconds))
        }
        lines.append("")
        lines.append("結果：PASS")
        for line in lines {
            shared.append(line)
            print("[idle] \(line)")
        }
        print("[idle] 報告：\(path)")
        exit(0)
    }
}

// MARK: - 單一分頁記憶體

/// `SCOPE_MEM_TEST=1`：量「1 個分頁」的成本。
///
/// 分兩次：新分頁頁面（引擎本身的底），然後載入一個真實網站。兩個數字的差
/// 才是「一個網頁」的成本，而 baseline 是「就算不開網頁也要付」的部分 ——
/// 之後 M3 做休眠時，能省的只有前者。
@MainActor
private enum MemoryProbe {

    static func start(_ environment: [String: String]) {
        let target = environment["SCOPE_MEM_URL"] ?? "https://example.com/"
        print("[mem] 目標：\(target)")

        waitForReady(attempt: 0) { controller in
            baseline(controller) {
                load(target, into: controller) {
                    after(2.0) {
                        let snapshot = measure(label: "真實網站")
                        report(target: target, snapshot: snapshot)
                        exit(0)
                    }
                }
            }
        }
    }

    private static func waitForReady(attempt: Int,
                                     _ body: @escaping @MainActor (BrowserWindowController) -> Void) {
        guard attempt < 150 else {
            print("[mem] 等不到可用的視窗")
            exit(2)
        }
        after(0.2) {
            guard let controller = NSApp.windows
                .compactMap({ $0.windowController as? BrowserWindowController })
                .first,
                controller.window?.isVisible == true,
                let surface = controller.debugActiveCEFSurface,
                surface.isBrowserCreated
            else {
                waitForReady(attempt: attempt + 1, body)
                return
            }
            body(controller)
        }
    }

    private static func baseline(_ controller: BrowserWindowController,
                                 _ next: @escaping @MainActor () -> Void) {
        // 新分頁頁面（about:blank 換成的內建頁）已經載入，等一拍讓 renderer 完成首次繪製。
        after(1.5) {
            let snapshot = measure(label: "新分頁（內建頁）")
            print("[mem] 新分頁：總 \(formatBytes(snapshot.total))"
                  + "（主進程 \(formatBytes(snapshot.main))，renderer \(snapshot.renderers)）")
            next()
        }
    }

    private static func load(_ raw: String, into controller: BrowserWindowController,
                             _ next: @escaping @MainActor () -> Void) {
        guard let url = URL(string: raw) else {
            print("[mem] 網址無效：\(raw)")
            exit(2)
        }
        controller.debugActiveSurface?.load(url)

        // 等載入完成：`isLoading` 由 store 更新，輪詢它比猜時間可靠。
        var waited = 0.0
        func poll() {
            after(0.25) {
                waited += 0.25
                let tab = controller.debugTabs.first
                if tab?.isLoading == false || waited > 30 {
                    print(String(format: "[mem] 載入結束（%.1fs）title=%@", waited, tab?.title ?? "nil"))
                    next()
                } else {
                    poll()
                }
            }
        }
        poll()
    }

    struct Snapshot {
        let label: String
        let main: UInt64
        let helpers: UInt64
        let renderers: Int
        let helperCount: Int
        var total: UInt64 { main + helpers }
    }

    static func measure(label: String) -> Snapshot {
        let processes = ProcessSampler.bundleProcesses()
        let own = ProcessSampler.ownFootprint()
        return Snapshot(label: label,
                        main: own.footprint,
                        helpers: ProcessSampler.totalFootprint(processes),
                        renderers: processes.filter { $0.path.contains("Helper (Renderer)") }.count,
                        helperCount: processes.count)
    }

    private static func report(target: String, snapshot: Snapshot) {
        print("")
        print("== 單一分頁記憶體 ==")
        print("主進程            \(formatBytes(snapshot.main))")
        print("helper（\(snapshot.helperCount) 個）  \(formatBytes(snapshot.helpers))")
        print("總計              \(formatBytes(snapshot.total))")
        print("renderer 數       \(snapshot.renderers)")
        print("頁面              \(target)")
        print("")
        print("結果：PASS")
    }
}

/// 在主執行緒延後執行。
///
/// 用 `DispatchQueue.main.asyncAfter` 而不是 `Timer`：`Timer` 需要 run loop
/// 轉動才觸發，而診斷流程有時在 `CefInitialize` 阻塞期間排程 —— 那段時間
/// run loop 不轉，一次過排的 timer 會在恢復時全部補跑（C2 踩過）。
@MainActor
private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        MainActor.assumeIsolated(body)
    }
}
