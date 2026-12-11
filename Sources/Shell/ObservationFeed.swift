import Foundation
import Browser
import CEFContent

/// 觀測資料的唯一擁有者。引擎的事件環是**消費性**的：兩邊各自 `drain()` 會有一邊永遠是空的，而且不會報錯。
///
/// - 定時排空，無論面板開著還是關著。
/// - 面板、診斷、匯出都讀同一份 `latest`。
@MainActor
final class ObservationFeed {

    /// 一次排空＋聚合的結果。兩份報告都是**累計值**，不是這一秒的增量。
    struct Snapshot {
        let resources: ResourceReport
        let network: NetworkReport
        let sampledAt: Date
        let resourceMilliseconds: Double
        let networkMilliseconds: Double
    }

    private(set) var latest: Snapshot?

    /// 已見過的 browser id，用來分辨 `pending` 與 `stale`。
    private var everMapped: Set<Int> = []

    private var ledger = NetworkLedger()
    private var timer: DispatchSourceTimer?
    private(set) var tickCount = 0

    /// 第一個樣本的時間；`nil` = 還沒有任何樣本。
    private(set) var firstSampleAt: Date?

    var samplingSeconds: Double {
        firstSampleAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    /// 每個分頁最近的 CPU 樣本（環形）。報告用中位數，因為瞬時值受載入與 GC 影響太大。
    private var cpuHistory: [UUID: [Double]] = [:]

    static let cpuMedianWindow = 60

    /// 樣本太少時中位數沒有意義。
    static let cpuMedianMinimumSamples = 10

    /// 單核百分比；樣本不足回 nil。
    func cpuMedian(for id: UUID) -> Double? {
        guard let samples = cpuHistory[id],
              samples.count >= Self.cpuMedianMinimumSamples else { return nil }
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }

    func cpuSampleCount(for id: UUID) -> Int {
        cpuHistory[id]?.count ?? 0
    }

    /// 由 `BrowserWindowController` 注入。
    var tabsProvider: (() -> [BrowserWindowController.DebugTabInfo])?

    /// 資源歸因與網路報告各自的耗時（指數移動平均，毫秒）。
    private(set) var resourceMeanMilliseconds: Double = 0
    private(set) var networkMeanMilliseconds: Double = 0

    var onSnapshot: ((Snapshot) -> Void)?

    /// 比匯出用的多。
    static let originsInPanel = 12

    // MARK: - 生命週期

    /// 重複呼叫是安全的。
    func start() {
        guard timer == nil else { return }
        // `SCOPE_OBS_HZ`：取樣頻率（預設 1Hz），用來量測定時喚醒的代價。
        // **取樣器與排空的兩條 timer 一定要同一個頻率**，否則另一條照樣會喚醒。
        let hz = ProcessInfo.processInfo.environment["SCOPE_OBS_HZ"].flatMap(Double.init) ?? 1
        let interval = hz > 0 ? 1.0 / hz : 1.0
        ObservationSampler.shared.start(interval: interval)
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(150))
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                // 明確丟棄回傳值，否則 `assumeIsolated` 的泛型推導會與 `Void` 衝突。
                _ = self?.refreshNow()
            }
        }
        source.resume()
        timer = source
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// 診斷開始前呼叫，避免上一輪的數字令斷言假性通過。
    func reset() {
        ledger = NetworkLedger()
        everMapped = []
        latest = nil
        tickCount = 0
        firstSampleAt = nil
        cpuHistory = [:]
    }

    // MARK: - 失敗請求

    /// 最近的失敗請求（4xx／5xx／0），到最近一次排空為止。
    func failedRequests(for id: UUID) -> [FailedRequestEntry] {
        ledger.failedRequests(for: id)
    }

    func clearFailedRequests(for id: UUID) {
        ledger.clearFailedRequests(for: id)
    }

    // MARK: - 量一次

    @discardableResult
    func refreshNow() -> Snapshot? {
        let resourcesStart = DispatchTime.now().uptimeNanoseconds

        let tabs = tabsProvider?() ?? []
        var tabIDByBrowser: [Int: UUID] = [:]
        var titles: [UUID: String] = [:]
        for tab in tabs {
            tabIDByBrowser[tab.browserIdentifier] = tab.id
            titles[tab.id] = tab.title
        }

        let resources = buildResources(tabs: tabs)
        let resourcesEnd = DispatchTime.now().uptimeNanoseconds

        // 逐個欄位寫出來：漏了欄位不會編譯失敗，只會令報告少一種資訊。
        let samples = ResourceStream.drain()
        let events = samples.map { sample in
            ResourceEvent(sequence: sample.sequence,
                          browserID: sample.browserID,
                          rawType: sample.rawType,
                          url: sample.url,
                          firstParty: sample.firstParty,
                          transferBytes: sample.transferBytes,
                          durationMS: sample.durationMS,
                          ttfbMS: sample.ttfbMS,
                          httpStatus: sample.httpStatus,
                          urlTruncated: sample.urlTruncated,
                          tabID: tabIDByBrowser[sample.browserID])
        }
        ledger.noteEngineCounters(dropped: ResourceStream.droppedEvents,
                                  cancelled: ResourceStream.cancelledRequests)
        ledger.ingest(events)
        let network = ledger.report(titles: titles, originsPerTab: Self.originsInPanel)
        let networkEnd = DispatchTime.now().uptimeNanoseconds

        tickCount += 1
        let resourceMS = Double(resourcesEnd - resourcesStart) / 1_000_000
        let networkMS = Double(networkEnd - resourcesEnd) / 1_000_000
        // α = 0.1，大約是最近 10 個樣本的平均。
        resourceMeanMilliseconds += (resourceMS - resourceMeanMilliseconds) * 0.1
        networkMeanMilliseconds += (networkMS - networkMeanMilliseconds) * 0.1

        let snapshot = Snapshot(
            resources: resources,
            network: network,
            sampledAt: Date(),
            resourceMilliseconds: resourceMS,
            networkMilliseconds: networkMS
        )
        recordCPU(resources)
        if firstSampleAt == nil {
            firstSampleAt = snapshot.sampledAt
        }
        latest = snapshot
        onSnapshot?(snapshot)
        return snapshot
    }

    /// 只收 `ok` 且有數值的樣本；把「不知道」當 0 會拉低中位數。
    private func recordCPU(_ report: ResourceReport) {
        var alive: Set<UUID> = []
        for tab in report.tabs {
            guard tab.state == .ok, let cpu = tab.cpuPercent else { continue }
            alive.insert(tab.id)
            var samples = cpuHistory[tab.id] ?? []
            samples.append(cpu)
            if samples.count > Self.cpuMedianWindow {
                samples.removeFirst(samples.count - Self.cpuMedianWindow)
            }
            cpuHistory[tab.id] = samples
        }
        for id in cpuHistory.keys where !alive.contains(id) && !report.tabs.contains(where: { $0.id == id }) {
            cpuHistory.removeValue(forKey: id)
        }
    }

    private func buildResources(tabs: [BrowserWindowController.DebugTabInfo]) -> ResourceReport {
        let snapshot = ObservationSampler.shared.current()
        let processes = snapshot.processes.map {
            ProcessResource(pid: $0.pid, role: $0.role,
                            cpuPercent: $0.cpuPercent,
                            footprintBytes: $0.footprintBytes)
        }
        let identities = tabs.map {
            TabIdentity(id: $0.id, browserID: $0.browserIdentifier, title: $0.title,
                        isHibernated: $0.isDormant)
        }
        let mapping = Observation.rendererPIDsByBrowser
        everMapped.formUnion(mapping.keys)
        return ResourceAttribution.build(tabs: identities,
                                         mapping: mapping,
                                         processes: processes,
                                         previouslyMapped: everMapped)
    }
}
