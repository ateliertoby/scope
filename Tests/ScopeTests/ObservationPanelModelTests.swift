import Foundation
import Testing

@testable import Browser

/// C3 面板的純邏輯：合併、排序、三層導航。
///
/// 這裡鎖的四類錯都不會報錯：
///
/// | 錯法 | 症狀 | 對應測試 |
/// |---|---|---|
/// | 沒有網路事件的分頁補 0 | 面板顯示「0 B」，看起來像這頁沒下載東西 | `missingNetworkIsNilNotZero` |
/// | 未量到的排到前面 | 「—」排在第一名，使用者以為那一頁有問題 | `unmeasuredRanksLast` |
/// | 三層導航靠畫面 state | 關掉分頁之後停在一個不存在的來源清單 | `closedTabFallsBackToOverview` |
/// | 面板自己算數字 | 面板與匯出報告不一致，而兩者都「看起來對」 | `panelNumbersComeFromReport` |
@Suite("C3 面板模型")
struct ObservationPanelModelTests {

    // MARK: - 夾具

    private func tab(_ index: Int, browserID: Int? = nil) -> TabIdentity {
        TabIdentity(id: UUID(),
                    browserID: browserID ?? index + 1,
                    title: "tab\(index)")
    }

    private func process(_ pid: Int32, cpu: Double? = 10, bytes: UInt64 = 200) -> ProcessResource {
        ProcessResource(pid: pid, role: "renderer", cpuPercent: cpu, footprintBytes: bytes)
    }

    private func event(tab: UUID?, url: String, bytes: Int64, sequence: Int64 = 0) -> ResourceEvent {
        ResourceEvent(sequence: sequence,
                      browserID: 1,
                      rawType: 3,
                      url: url,
                      firstParty: "https://example.com/",
                      transferBytes: bytes,
                      durationMS: 1,
                      httpStatus: 200,
                      urlTruncated: false,
                      tabID: tab)
    }

    // MARK: - 合併

    @Test("沒有網路事件的分頁：networkBytes 是 nil，不是 0")
    func missingNetworkIsNilNotZero() {
        let identity = tab(0)
        let resources = ResourceAttribution.build(tabs: [identity],
                                                  mapping: [1: [100]],
                                                  processes: [process(100)])
        var ledger = NetworkLedger()
        ledger.ingest([event(tab: nil, url: "https://other.test/x", bytes: 10)])

        let model = PanelModel.build(resources: resources,
                                     network: ledger.report(titles: [:]),
                                     at: Date())
        let row = try! #require(model?.row(id: identity.id))

        // 這條是整個面板最重要的一條：0 與「不知道」在診斷場景裡是相反結論。
        #expect(row.networkBytes == nil)
        #expect(row.requestCount == nil)
        #expect(row.thirdPartyShare == nil)
        // 資源那一邊仍然有數字 —— 兩邊是獨立的量測，不應該互相補值。
        #expect(row.footprintBytes == 200)
    }

    @Test("只有網路資料的分頁：仍然顯示，但標記為已關閉（不當成還開著）")
    func networkOnlyTabIsShownButClosed() {
        let id = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([event(tab: id, url: "https://example.com/a", bytes: 500)])

        let model = PanelModel.build(resources: nil,
                                     network: ledger.report(titles: [id: "只看得到網路"]),
                                     at: Date())
        let row = try! #require(model?.rows.first)

        #expect(model?.rows.count == 1)
        #expect(row.title == "只看得到網路")
        #expect(row.networkBytes == 500)
        #expect(row.cpuPercent == nil)
        #expect(row.state == .pending)
        // 這一行是關鍵：關掉的分頁會留在網路記帳裡（總量要對得上），
        // 但它不是一個可以點進去的分頁。把它當成開著，導航就會停在
        // 一個不存在的地方 —— C3 第一版正是這樣被斷言抓到的。
        #expect(row.isOpen == false)
        #expect(model?.openTabIDs.isEmpty == true)
    }

    @Test("面板的數字直接來自報告，沒有自己再算一次")
    func panelNumbersComeFromReport() {
        let identity = tab(0)
        let resources = ResourceAttribution.build(tabs: [identity],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 7.5, bytes: 4242)])
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: identity.id, url: "https://example.com/a", bytes: 300, sequence: 0),
            event(tab: identity.id, url: "https://cdn.test/b", bytes: 200, sequence: 1),
        ])
        let network = ledger.report(titles: [identity.id: identity.title])

        let model = try! #require(PanelModel.build(resources: resources,
                                                   network: network,
                                                   at: Date()))
        let row = try! #require(model.row(id: identity.id))
        let netRow = try! #require(network.tabs.first)

        #expect(row.cpuPercent == 7.5)
        #expect(row.footprintBytes == 4242)
        #expect(row.networkBytes == netRow.bytes)
        #expect(row.requestCount == netRow.requestCount)
        #expect(row.thirdPartyShare == netRow.thirdPartyShare)
        // 來源清單也必須是同一份，不是重新排序的另一份。
        #expect(row.origins == netRow.origins)
        #expect(row.restBytes == netRow.otherOriginBytes + netRow.overflowBytes)
    }

    @Test("來源加總 + 其餘 = 分頁 bytes（面板顯示的份額不會加不到 100%）")
    func originSharesAddUp() {
        let id = UUID()
        var ledger = NetworkLedger()
        for index in 0..<8 {
            ledger.ingest([event(tab: id,
                                 url: "https://host\(index).test/x",
                                 bytes: Int64(100 * (index + 1)),
                                 sequence: Int64(index))])
        }
        let network = ledger.report(titles: [id: "t"], originsPerTab: 3)
        let model = try! #require(PanelModel.build(resources: nil, network: network, at: Date()))
        let row = try! #require(model.rows.first)

        #expect(row.origins.count == 3)
        #expect(row.origins.map(\.bytes) == [800, 700, 600])
        #expect(row.origins.reduce(UInt64(0)) { $0 + $1.bytes } + row.restBytes == row.networkBytes)
        #expect(row.hiddenOriginCount == 5)
    }

    // MARK: - 排序

    @Test("未量到的一律排最後，不是當成 0 排在中間")
    func unmeasuredRanksLast() {
        let first = tab(0, browserID: 1)
        let second = tab(1, browserID: 2)
        let third = tab(2, browserID: 3)
        // tab2 完全沒有 pid（pending），tab1 有 5% CPU、tab0 有 20%。
        let resources = ResourceAttribution.build(
            tabs: [first, second, third],
            mapping: [1: [100], 2: [101]],
            processes: [process(100, cpu: 20, bytes: 300), process(101, cpu: 5, bytes: 900)]
        )
        let model = try! #require(PanelModel.build(resources: resources, network: nil, at: Date()))

        #expect(model.ranked(by: .cpu).map(\.id) == [first.id, second.id, third.id])
        // 記憶體：second 900 > first 300，pending 的仍然最後。
        #expect(model.ranked(by: .memory).map(\.id) == [second.id, first.id, third.id])
        // 全部沒有網路資料時，順序不應該變成「隨機」—— 保持原本的相對次序。
        #expect(model.ranked(by: .network).count == 3)
        #expect(model.ranked(by: .network).last?.id == third.id)
    }

    @Test("peak 只看量到的值：全部未量到時是 nil 而不是 0")
    func peakIgnoresUnmeasured() {
        let identity = tab(0)
        let pending = ResourceAttribution.build(tabs: [identity], mapping: [:], processes: [])
        let model = try! #require(PanelModel.build(resources: pending, network: nil, at: Date()))

        #expect(model.peak(for: .cpu) == nil)
        #expect(model.peak(for: .memory) == nil)
        #expect(model.peak(for: .network) == nil)
    }

    // MARK: - 顯示（`—` 與 0 的分界）

    @Test("量不到顯示「—」，量到 0 顯示 0")
    func dashMeansUnmeasuredNotZero() {
        let identity = tab(0)
        let resources = ResourceAttribution.build(tabs: [identity],
                                                  mapping: [:],
                                                  processes: [])
        let pendingRow = try! #require(PanelModel.build(resources: resources,
                                                        network: nil, at: Date())?.rows.first)
        #expect(pendingRow.displayValue(for: .cpu) == "—")
        #expect(pendingRow.displayValue(for: .memory) == "—")

        // 量到 0 的情況：真的沒有在用 CPU，與「不知道」是相反結論。
        let measured = ResourceAttribution.build(tabs: [identity],
                                                 mapping: [1: [100]],
                                                 processes: [process(100, cpu: 0, bytes: 0)])
        let zeroRow = try! #require(PanelModel.build(resources: measured,
                                                     network: nil, at: Date())?.rows.first)
        #expect(zeroRow.displayValue(for: .cpu) == "0.0%")
        #expect(zeroRow.displayValue(for: .memory) == "0 B")
    }

    // MARK: - 導航

    @Test("3 次互動到單一來源：⌘⇧E → 分頁 → 來源")
    func threeInteractionsToOneOrigin() {
        var navigator = PanelNavigator()
        let id = UUID()

        navigator.panelOpened()
        #expect(navigator.level == .overview)
        #expect(navigator.canGoBack == false)

        navigator.openOrigins(tabID: id)
        #expect(navigator.level == .origins(tabID: id))
        #expect(navigator.focusedOrigin == nil)

        navigator.openOrigin("https://cdn.test", tabID: id)
        #expect(navigator.level == .origin(tabID: id, origin: "https://cdn.test"))
        #expect(navigator.focusedOrigin == "https://cdn.test")
        #expect(navigator.interactionCount == 3)
    }

    @Test("返回逐層退，總覽時不動")
    func backUnwindsOneLevel() {
        var navigator = PanelNavigator()
        let id = UUID()
        navigator.panelOpened()
        navigator.openOrigins(tabID: id)
        navigator.openOrigin("https://cdn.test", tabID: id)

        navigator.back()
        #expect(navigator.level == .origins(tabID: id))
        navigator.back()
        #expect(navigator.level == .overview)
        navigator.back()
        #expect(navigator.level == .overview)
        #expect(navigator.canGoBack == false)
        // 點擊次數是「這個人點了幾次」，返回不應該扣回去 ——
        // 否則診斷就再也說不出「3 次點擊」。
        #expect(navigator.interactionCount == 3)
    }

    @Test("正在看的分頁被關掉：回到總覽，不會停在一個不存在的清單")
    func closedTabFallsBackToOverview() {
        var navigator = PanelNavigator()
        let alive = UUID()
        let closed = UUID()

        navigator.panelOpened()
        navigator.openOrigins(tabID: closed)

        #expect(navigator.reconcile(existingTabIDs: [alive, closed]) == false)
        #expect(navigator.level == .origins(tabID: closed))

        #expect(navigator.reconcile(existingTabIDs: [alive]) == true)
        #expect(navigator.level == .overview)
    }

    @Test("升級階梯：三級都有名稱與說明，現在標在 L1")
    func upgradeLadderIsComplete() {
        #expect(ObservabilityLevel.allCases.count == 3)
        #expect(ObservabilityLevel.current == .sampling)
        for level in ObservabilityLevel.allCases {
            #expect(!level.label.isEmpty)
            #expect(!level.detail.isEmpty)
        }
    }
}
