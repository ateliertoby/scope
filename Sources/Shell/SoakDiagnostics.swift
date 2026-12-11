import AppKit
import CEFContent
import Foundation

/// 長時間 soak、啟動與記憶體量測。報告每次取樣都整份覆寫，中途崩潰也留有最後的數據。
/// - `SCOPE_SOAK_MINUTES=30`：時長（分鐘，可以是小數）
/// - `SCOPE_SOAK_CYCLE=25`／`SCOPE_SOAK_SAMPLE=15`：切換分頁／取樣的間隔（秒）
/// - `SCOPE_SOAK_REPORT=/path`：報告檔（預設 `/tmp/scope-soak/report.txt`）
/// - `SCOPE_SOAK_TIMEOUT=90`：等全部分頁載入的上限（秒）
/// - `SCOPE_MEM_TEST=1`：只量單一分頁的記憶體
@MainActor
enum SoakDiagnostics {

    /// 10 個真實網站，刻意混合靜態／動態、純文字／大量資源。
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

        // `SCOPE_IDLE_PROBE=<秒>`：閒置探針。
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

/// 主執行緒寫入、背景看門狗讀取。用鎖而不是 actor：主執行緒卡住時看門狗仍然要讀得到。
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

    /// 追加一行並立即整份寫回：append 到一半被殺會留下半行。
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

    private var previousCPUTime: UInt64 = 0
    private var previousSampleTime = Date()

    private var firstFootprint: UInt64 = 0
    private var baselineFootprint: UInt64 = 0
    private var peakFootprint: UInt64 = 0
    private var lastFootprint: UInt64 = 0
    private var lastRendererCount = 0
    private var lastHelperCount = 0
    private var lastMainFootprint: UInt64 = 0

    /// 有沒有開休眠（`SCOPE_SOAK_HIB=1`）。開了之後 footprint 會大幅震盪，
    /// 所以要用峰值對比早期窗口的最高一格，不是用最後一格。
    private let hibernationMode: Bool
    /// 早期窗口內的最高一格（休眠模式的基線）。
    private var baselineWindowMax: UInt64 = 0
    /// 取過幾次「前台不是引擎」的樣本（休眠誤判的證據）。
    private var activeNotEngineSamples = 0
    private var activeNotEngineStreak = 0

    private var crashReportsBefore = 0
    private var openStartedAt = Date()
    private var baselineElapsed: Double = 0
    private var siteStatus: [(url: String, title: String, loaded: Bool, readyState: String)] = []

    /// 每次取樣的整機 CPU %（本 app 全部進程）。保留全部樣本：比較要看分佈，不是瞬時值。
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
            // 條件要寫進報告，否則兩份報告無法比較。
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

    /// 等所有分頁完成載入。剛開的分頁 `isLoading` 本來就是 false，所以至少等 3 秒，
    /// 再用 `document.readyState` 分辨「載完」與「失敗」。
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

    /// 逐個分頁問 renderer：`readyState|location.href`。序列執行，免得 console 輸出交錯。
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

    /// 主執行緒心跳。看門狗在背景隊列，主執行緒卡住時仍然活著。
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let threshold = max(sampleInterval * 2, 20)
        // 用區域常數捕捉，避免 `@Sendable` handler 捕捉 self。
        let state = shared!
        timer.schedule(deadline: .now() + threshold, repeating: 2)

        // 一定要標明 `@Sendable`：否則 closure 會繼承 `@MainActor` 隔離，
        // 在背景隊列執行時 runtime 每次都會報 data race。
        let handler: @Sendable () -> Void = {
            let gap = state.secondsSinceHeartbeat()
            if gap > threshold {
                _ = state.recordStall(gap)
                // 歸零，避免同一次卡頓被重複記錄。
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

        // 5 分鐘之後才取穩定基線：前幾分鐘仍在建快取、開連線。
        if baselineFootprint == 0, elapsed >= min(300, minutes * 60 / 6) {
            baselineFootprint = footprint
            baselineElapsed = elapsed
        }

        // 休眠模式取早期窗口的最高一格：footprint 會隨醒著的 renderer 數大幅震盪。
        if hibernationMode, elapsed <= min(300, minutes * 60 / 6) {
            if footprint > baselineWindowMax {
                baselineWindowMax = footprint
                baselineElapsed = elapsed
            }
        }

        let hibernated = controller.debugHibernatedCount
        let engines = controller.debugRealSurfaceCount
        // 「前台不是引擎」= 休眠誤判。還原那一刻前台是 snapshot 屬正常，
        // 所以跳過正在還原的，而且要連續兩次取樣都見到才算。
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

        // `wall` 太短不算百分比：分母太小會得出假的尖峰。
        let cpuPercent = wall > 0.5 ? Double(cpuDelta) / 1e9 / wall * 100 : 0
        if wall > 0.5 {
            cpuSamples.append(cpuPercent)
        }
        // 不用 `%@`：它的寬度修飾對 Swift String 不可靠。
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
            // 每完成一輪就重新載入當前頁，令 soak 有導航與網絡活動。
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
            // 最後一格只反映當時有幾個 renderer 醒著，與泄漏無關。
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
        // 休眠不會改網址；跑去 about:blank 就代表使用者失去了那一頁。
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

        // CPU 分佈，用來對照 `SCOPE_OBS_OFF` 開與關。
        let sortedCPU = cpuSamples.sorted()
        let cpuMedian = sortedCPU.isEmpty ? 0 : sortedCPU[sortedCPU.count / 2]
        let cpuMean = sortedCPU.isEmpty ? 0 : sortedCPU.reduce(0, +) / Double(sortedCPU.count)
        let cpuMax = sortedCPU.last ?? 0
        lines.append(String(format: "CPU（整機 %%）：中位 %.2f／平均 %.2f／最大 %.2f（%d 個樣本）",
                            cpuMedian, cpuMean, cpuMax, sortedCPU.count))

        let observationOff = ProcessInfo.processInfo.environment["SCOPE_OBS_OFF"] != nil
        let cost = ObservationSampler.shared.current().cost
        // 觀測層的成本分開列。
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

        // 機器可讀的鍵值，`scripts/soak-ab.sh` 會解析這一行。
        lines.append(String(format: "AB cpu median=%.2f mean=%.2f max=%.2f samples=%d",
                            cpuMedian, cpuMean, cpuMax, sortedCPU.count))
        if observationOff {
            lines.append("AB obs off")
        } else {
            lines.append(String(format: "AB obs on ticks=%d sample_median_ms=%.2f sample_mean_ms=%.2f",
                                cost.samples, cost.medianMilliseconds, cost.averageMilliseconds))
        }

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

        // 先驗真的有休眠發生過，否則「誤休眠 0 次」會空真通過。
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
            // 走正常退出流程，同時驗到帶著 10 個已載入網站 quit。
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
/// 真實網站每次載入的內容都不同，差異遠大過觀測層的成本，所以要固定內容才量得到。
@MainActor
private enum IdleProbe {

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
            // 等新分頁載入與首次繪製。
            after(3.0) {
                // 第一個樣本只建立基準，不計入分佈。
                var previous = cpuTime()
                var previousTime = Date()
                var samples: [Double] = []
                let total = Int(seconds / interval)

                // 區域函式不繼承外層 closure 的 actor 隔離，所以要標明 `@MainActor`。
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

    /// 全部本 app 進程的累計 CPU 時間（奈秒），與 soak 用同一個來源。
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
            // 取樣在背景隊列，資源歸因與網路報告在主執行緒；合計換算成一個核心的百分比。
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

/// `SCOPE_MEM_TEST=1`：先量新分頁頁面（引擎的底），再量一個真實網站，差值就是一個網頁的成本。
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
        // 等 renderer 完成首次繪製。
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

/// 用 `DispatchQueue.main.asyncAfter` 而不是 `Timer`：`CefInitialize` 阻塞期間
/// 排的 timer 會在 run loop 恢復時一次過補跑。
@MainActor
private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        MainActor.assumeIsolated(body)
    }
}
