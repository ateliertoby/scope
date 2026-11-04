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

    /// 分頁清單。由 `BrowserWindowController` 注入 —— 這一層不認識視窗。
    var tabsProvider: (() -> [BrowserWindowController.DebugTabInfo])?

    /// 每次成功聚合之後呼叫（主執行緒）。
    var onSnapshot: ((Snapshot) -> Void)?

    /// 面板每個分頁顯示幾個來源。多過匯出用的 5：面板是給人看的，
    /// 「這頁在跟誰說話」需要多幾行才看得出來。
    static let originsInPanel = 12

    // MARK: - 生命週期

    /// 開始 1Hz 取樣。重複呼叫是安全的（已經在跑就什麼都不做）。
    func start() {
        guard timer == nil else { return }
        ObservationSampler.shared.start()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(150))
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
        let snapshot = Snapshot(
            resources: resources,
            network: network,
            sampledAt: Date(),
            resourceMilliseconds: Double(resourcesEnd - resourcesStart) / 1_000_000,
            networkMilliseconds: Double(networkEnd - resourcesEnd) / 1_000_000
        )
        latest = snapshot
        onSnapshot?(snapshot)
        return snapshot
    }

    private func buildResources(tabs: [BrowserWindowController.DebugTabInfo]) -> ResourceReport {
        let snapshot = ObservationSampler.shared.current()
        let processes = snapshot.processes.map {
            ProcessResource(pid: $0.pid, role: $0.role,
                            cpuPercent: $0.cpuPercent,
                            footprintBytes: $0.footprintBytes)
        }
        let identities = tabs.map {
            TabIdentity(id: $0.id, browserID: $0.browserIdentifier, title: $0.title)
        }
        let mapping = Observation.rendererPIDsByBrowser
        everMapped.formUnion(mapping.keys)
        return ResourceAttribution.build(tabs: identities,
                                         mapping: mapping,
                                         processes: processes,
                                         previouslyMapped: everMapped)
    }
}
