import Foundation
import Testing

import Browser

/// 歸因的聚合邏輯。
///
/// 這裡鎖的是三類「不會報錯」的錯：
///
/// | 錯法 | 症狀 | 對應測試 |
/// |---|---|---|
/// | 把共用進程的記憶體算給兩個 tab 各一份 | 總和比實際多，排行失真 | `sharedProcessIsSplitBetweenTabs` |
/// | 把「量不到」當成 0 | 面板顯示 0%，看起來像沒在用 | `firstSampleWithoutCPUIsNil` |
/// | 未歸屬的進程被丟掉 | 總和對不上，而且說不出差在哪 | `unattributedRendererIsNotLost` |
@Suite("資源歸因")
struct ObservationModelTests {

    private func tab(_ index: Int, browserID: Int? = nil) -> TabIdentity {
        let id = UUID()
        return TabIdentity(id: id,
                           browserID: browserID ?? index + 1,
                           title: "tab\(index)")
    }

    private func process(_ pid: Int32,
                         role: String = "renderer",
                         cpu: Double? = 10,
                         bytes: UInt64 = 100) -> ProcessResource {
        ProcessResource(pid: pid, role: role, cpuPercent: cpu, footprintBytes: bytes)
    }

    @Test("一個 tab 一個進程：數字原樣")
    func singleTabSingleProcess() {
        let identity = tab(0)
        let report = ResourceAttribution.build(
            tabs: [identity],
            mapping: [1: [100]],
            processes: [process(100, cpu: 12.5, bytes: 200)]
        )

        #expect(report.tabs.count == 1)
        #expect(report.tabs[0].state == .ok)
        #expect(report.tabs[0].cpuPercent == 12.5)
        #expect(report.tabs[0].footprintBytes == 200)
        #expect(report.tabs[0].isShared == false)
        #expect(report.isConsistent)
    }

    @Test("共用進程：兩個 tab 各拿一半，總和不變")
    func sharedProcessIsSplitBetweenTabs() {
        let first = tab(0, browserID: 1)
        let second = tab(1, browserID: 2)
        let report = ResourceAttribution.build(
            tabs: [first, second],
            mapping: [1: [100], 2: [100]],
            processes: [process(100, cpu: 40, bytes: 800)]
        )

        #expect(report.tabs.allSatisfy { $0.state == .ok })
        #expect(report.tabs.allSatisfy { $0.isShared })
        #expect(report.tabs[0].footprintBytes == 400)
        #expect(report.tabs[1].footprintBytes == 400)
        #expect(report.tabs[0].cpuPercent == 20)
        // 各拿一半之後合計仍然是 800，不是 1600。
        #expect(report.attributedRendererBytes == 800)
        #expect(report.allRendererBytes == 800)
        #expect(report.isConsistent)
    }

    @Test("映射還在但進程已經死了：stale，而且不顯示數字")
    func deadProcessBecomesStale() {
        let identity = tab(0)
        let report = ResourceAttribution.build(
            tabs: [identity],
            mapping: [1: [999]],
            processes: [process(100)]
        )

        #expect(report.tabs[0].state == .stale)
        // 關鍵：不是 0，是 nil。「renderer 死了」與「renderer 沒在用記憶體」
        // 是兩件完全不同的事，前者要人去處理。
        #expect(report.tabs[0].footprintBytes == nil)
        #expect(report.tabs[0].cpuPercent == nil)
        #expect(report.tabs[0].processCount == 0)
    }

    @Test("未收到握手：pending")
    func missingMappingIsPending() {
        let report = ResourceAttribution.build(
            tabs: [tab(0)],
            mapping: [:],
            processes: [process(100)]
        )

        #expect(report.tabs[0].state == .pending)
        #expect(report.tabs[0].footprintBytes == nil)
    }

    @Test("未歸屬的 renderer 不可以被丟掉")
    func unattributedRendererIsNotLost() {
        let report = ResourceAttribution.build(
            tabs: [tab(0)],
            mapping: [1: [100]],
            processes: [process(100, bytes: 300), process(200, bytes: 700)]
        )

        #expect(report.unattributed.rendererPIDs == [200])
        #expect(report.unattributed.rendererBytes == 700)
        #expect(report.tabs[0].footprintBytes == 300)
        // 這條就是「漏算」的守衛：300 + 700 必須等於 1000。
        #expect(report.allRendererBytes == 1000)
        #expect(report.isConsistent)
    }

    @Test("GPU／network 不會被算進任何 tab")
    func nonRendererProcessesStayOut() {
        let report = ResourceAttribution.build(
            tabs: [tab(0)],
            mapping: [1: [100]],
            processes: [
                process(100, bytes: 100),
                process(300, role: "gpu", bytes: 900),
                process(400, role: "network", bytes: 50),
            ]
        )

        #expect(report.tabs[0].footprintBytes == 100)
        #expect(report.unattributed.gpuBytes == 900)
        #expect(report.unattributed.networkBytes == 50)
        #expect(report.allRendererBytes == 100)
        #expect(report.isConsistent)
    }

    @Test("第一個樣本沒有 CPU：回 nil，不是 0")
    func firstSampleWithoutCPUIsNil() {
        let report = ResourceAttribution.build(
            tabs: [tab(0)],
            mapping: [1: [100]],
            processes: [process(100, cpu: nil)]
        )

        #expect(report.tabs[0].state == .ok)
        #expect(report.tabs[0].cpuPercent == nil)
        #expect(report.tabs[0].footprintBytes == 100)
    }

    @Test("映射被清掉但曾經有過：仍然是 stale，不是 pending")
    func purgedMappingStaysStale() {
        let identity = tab(0)
        let report = ResourceAttribution.build(
            tabs: [identity],
            mapping: [:],
            processes: [process(100)],
            previouslyMapped: [1]
        )

        // 映射表的 pid 每 5 秒會被清一次（避免 pid 重用接錯）。清掉之後
        // 若只看「有沒有 pid」，就會由 stale 退回 pending —— 於是「renderer
        // 死了」這件事在畫面上消失，變成「等緊」。這兩件事要人做的事完全不同。
        #expect(report.tabs[0].state == .stale)
        #expect(report.tabs[0].footprintBytes == nil)
    }

    @Test("排序：高 CPU 在前，未量到的排最後")
    func rankingPutsUnknownLast() {
        let report = ResourceAttribution.build(
            tabs: [tab(0), tab(1), tab(2)],
            mapping: [1: [100], 2: [200], 3: []],
            processes: [process(100, cpu: 5, bytes: 10), process(200, cpu: 50, bytes: 10)]
        )

        let ranked = report.rankedByCPU()
        #expect(ranked.map(\.title) == ["tab1", "tab0", "tab2"])
        #expect(ranked.first?.cpuPercent == 50)
        // 未量到的那個一定是 pending，不是 0%。
        #expect(ranked.last?.state == .pending)
        #expect(ranked.last?.cpuPercent == nil)
    }

    @Test("休眠的分頁是第四態，不是 pending 也不是 stale")
    func hibernatedTabIsItsOwnState() {
        // 休眠之後 browser 被關、pid 歸零。若不加第四態，歸因會把它判成
        // pending（第一次見到）或者 stale（曾經有 pid）—— 兩者在面板上
        // 都是「故障」，而休眠是正常狀態。這個分支要放在最前面才擋得住
        // `previouslyMapped`。
        let id = UUID()
        let identity = TabIdentity(id: id, browserID: 0, title: "sleepy", isHibernated: true)
        let report = ResourceAttribution.build(
            tabs: [identity],
            mapping: [:],
            processes: [process(100)],
            previouslyMapped: [0]
        )

        #expect(report.tabs[0].state == .hibernated)
        #expect(report.tabs[0].footprintBytes == nil)
        #expect(report.tabs[0].cpuPercent == nil)
        #expect(report.tabs[0].processCount == 0)
        // 那個 renderer 仍然要被算成「未歸屬」—— 它是 spare，不是這一頁的。
        #expect(report.unattributed.rendererPIDs == [100])
        #expect(report.isConsistent)
    }

    @Test("休眠分頁的面板行寫「休眠」，不是「—」")
    func hibernatedRowShowsDormantLabel() throws {
        // 走完整條路：歸因 → 面板資料 → 顯示字串。只斷言 `state` 不夠 ——
        // 使用者見到的是那一個字，而「—」的意思是「應該量得到但量不到」。
        let sleepy = TabIdentity(id: UUID(), browserID: 0, title: "sleepy", isHibernated: true)
        let resources = ResourceAttribution.build(tabs: [sleepy], mapping: [:], processes: [])
        let model = try #require(PanelModel.build(resources: resources, network: nil))
        let row = try #require(model.rows.first)
        #expect(row.state == .hibernated)
        #expect(row.displayValue(for: .memory) == "休眠")
        #expect(row.displayValue(for: .cpu) == "休眠")

        // 對照：未量到（非休眠）仍然是「—」。兩者不可以共用一個符號。
        let waiting = TabIdentity(id: UUID(), browserID: 0, title: "waiting")
        let pending = ResourceAttribution.build(tabs: [waiting], mapping: [:], processes: [])
        let pendingModel = try #require(PanelModel.build(resources: pending, network: nil))
        let pendingRow = try #require(pendingModel.rows.first)
        #expect(pendingRow.state == .pending)
        #expect(pendingRow.displayValue(for: .memory) == "—")
    }

}
