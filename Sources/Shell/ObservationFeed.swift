import Foundation
import Browser
import CEFContent

/// 觀測資料的唯一擁有者。
///
/// **為什麼需要它**：引擎的事件環（`ResourceStream`）是**消費性**的 ——
/// `drain()` 取走之後就沒有了。C2 的時候只有診斷在用，所以沒有問題；
/// C3 加了面板之後，如果兩邊各自排空，誰先跑誰拿到資料，另一邊永遠是空的，
/// 而且**兩邊都不會報錯**，只會顯示 0。
///
/// 所以這裡做成單一擁有者：
/// - 1Hz 定時排空，無論面板開著還是關著（SPEC §6.2 的「L1 永遠開啟」
///   指的是取樣，不是面板佔著畫面）。
/// - 面板、診斷、日後的匯出都讀同一份 `latest`。
/// - `refreshNow()` 給診斷做「現在立刻量一次」，與定時走同一條路。
@MainActor
final class ObservationFeed {

    /// 一次排空＋聚合的結果。
    ///
    /// `resources` 與 `network` 兩個都是「到此刻為止」的累計，不是這一秒的增量。
    /// 增量在診斷裡用「前後兩份相減」算，這樣即使中間有 tick 沒有跑到，
    /// 數字也不會偏 —— 累計值重複讀取是幂等的。
    struct Snapshot {
        let resources: ResourceReport
        let network: NetworkReport
        let sampledAt: Date
        let resourceMilliseconds: Double
        let networkMilliseconds: Double
    }

    private(set) var latest: Snapshot?

    /// 已見過的 browser id。用來令 `pending` 與 `stale` 分得開（C1 的教訓）。
    private var everMapped: Set<Int> = []

    private var ledger = NetworkLedger()
    private var timer: DispatchSourceTimer?
    private(set) var tickCount = 0

    /// 第一個樣本的時間。`nil` = 還沒有任何樣本。
    ///
    /// 報告的「累計量了幾秒」由它算出來 —— 這個數字很重要：10 秒的樣本與
    /// 10 分鐘的樣本，同一批數字的意思完全不同（快取、JIT、GC 都還在變）。
    private(set) var firstSampleAt: Date?

    /// 由第一個樣本到現在經過多少秒。
    var samplingSeconds: Double {
        firstSampleAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    /// 每個分頁最近的 CPU 樣本（環形，最多 60 個）。
    ///
    /// **為什麼要有它**：計劃 §8 的對照方法寫死「取 60 秒中位數」，理由是
    /// 瞬時值會被「剛剛載入完」與「剛好在 GC」支配 —— 拿兩個瞬時值比，
    /// 差距可以是 300%，而那與瀏覽器好壞無關。中位數才答得出「穩定下來之後
    /// 這頁吃多少」。
    private var cpuHistory: [UUID: [Double]] = [:]

    /// 中位數用最近幾個樣本（1 Hz × 60 秒）。
    static let cpuMedianWindow = 60

    /// 少於這個樣本數就不算中位數 —— 5 個樣本的中位數只是「其中一個值」。
    static let cpuMedianMinimumSamples = 10

    /// 某個分頁的 CPU 中位數（單核百分比）。樣本不足回 nil。
    func cpuMedian(for id: UUID) -> Double? {
        guard let samples = cpuHistory[id],
              samples.count >= Self.cpuMedianMinimumSamples else { return nil }
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }

    /// 某個分頁目前有多少個 CPU 樣本。
    func cpuSampleCount(for id: UUID) -> Int {
        cpuHistory[id]?.count ?? 0
    }

    /// 分頁清單。由 `BrowserWindowController` 注入 —— 這一層不認識視窗。
    var tabsProvider: (() -> [BrowserWindowController.DebugTabInfo])?

    /// 兩個階段各自花多少毫秒（指數移動平均）。
    ///
    /// 為什麼要長期平均而不是印最後一次：C5 量到觀測層令閒置 CPU 由 0.86% 升到
    /// 2.02%，而取樣器自報只有 2ms／秒 —— 中間約 9ms／秒不知去向。要找出它，
    /// 必須分開「資源歸因」與「網路報告」兩段，而且要看平均值（單次樣本在
    /// 0.1–3ms 之間跳，看不出趨勢）。EMA 每個 tick 只是一個乘加，可以常駐。
    private(set) var resourceMeanMilliseconds: Double = 0
    private(set) var networkMeanMilliseconds: Double = 0

    /// 每次成功聚合之後呼叫（主執行緒）。
    var onSnapshot: ((Snapshot) -> Void)?

    /// 面板每個分頁顯示幾個來源。多過匯出用的 5：面板是給人看的，
    /// 「這頁在跟誰說話」需要多幾行才看得出來。
    static let originsInPanel = 12

    // MARK: - 生命週期

    /// 開始 1Hz 取樣。重複呼叫是安全的（已經在跑就什麼都不做）。
    func start() {
        guard timer == nil else { return }
        // `SCOPE_OBS_HZ`：取樣頻率（預設 1Hz）。
        //
        // **這個旋鈕是為了回答一個量測出來的疑問，不是為了調參數**：C5 的閒置
        // 探針顯示觀測層令閒置 CPU 升約 1.2pp，但它自己量到的工時只有
        // 0.17pp（取樣 1.15ms + 歸因 0.5ms）。差額不在「做什麼」，而可能在
        // 「每秒醒一次」本身的代價（run loop、CEF 訊息泵、合成器都可能被叫醒）。
        // 如果降到 0.5Hz 之後差額減半，那個假設就成立 —— 然後才談要不要
        // 改成「閒置時降頻」。
        //
        // **兩條 timer 一定要同一個頻率**：取樣器（背景隊列）與排空（主隊列）
        // 各自獨立計時。只降一邊的話，另一邊照樣每秒醒 —— 那就不是在測
        // 「頻率的代價」，而是在測「其中一條 timer 還在不在」。
        let hz = ProcessInfo.processInfo.environment["SCOPE_OBS_HZ"].flatMap(Double.init) ?? 1
        let interval = hz > 0 ? 1.0 / hz : 1.0
        ObservationSampler.shared.start(interval: interval)
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(150))
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                // 明確丟棄回傳值：`assumeIsolated` 是泛型的，讓它推導成
                // `Snapshot?` 會與 `setEventHandler` 要求的 `Void` 衝突，
                // 而錯誤訊息完全指不到這一行真正的原因。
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

    /// 清空累計。診斷開始前呼叫，避免上一輪的數字令斷言假性通過。
    func reset() {
        ledger = NetworkLedger()
        everMapped = []
        latest = nil
        tickCount = 0
        firstSampleAt = nil
        cpuHistory = [:]
    }

    // MARK: - 失敗請求（M4 M2，Agent bridge）

    /// 某個分頁最近的失敗請求（4xx／5xx／0）。最多 50 條，到最近一次排空為止。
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

        // 排空與聚合。轉換逐個欄位寫出來，不用一行 `map`：漏一個欄位
        // （例如 `urlTruncated`）不會編譯失敗，只會令報告安靜地少一種資訊。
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
        // α = 0.1：大約是最近 10 個樣本的平均。1Hz 之下就是「最近 10 秒」，
        // 足夠穩定，又跟得上「打開面板之後變貴」這種變化。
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

    /// 把這一輪的 CPU 樣本推進歷史。
    ///
    /// 只收 `ok` 且真的有數值的樣本：`pending`／`stale` 是「不知道」，
    /// 把它們當 0 塞進歷史，中位數就會被一堆假 0 拉低 —— 那正是 C1 三態
    /// 想避免的事，只是換一個地方發生。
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
        // 關掉的分頁不要留在字典裡（它不會再更新，只會一直佔位）。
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
