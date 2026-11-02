import Foundation
import Testing

@testable import Browser

// MARK: - 插入位置 → 移動目標

@Test
func dropOnOwnPositionIsNoOp() {
    // [a,b,c,d]，把 a 放到自己前面 / 自己後面，都不應移動
    #expect(TabDropResolution.destinationIndex(insertionIndex: 0, from: 0, count: 4) == nil)
    #expect(TabDropResolution.destinationIndex(insertionIndex: 1, from: 0, count: 4) == nil)
}

@Test
func dropForwardAccountsForRemoval() {
    // 把 a（index 0）插到 c 之前（插入位置 2）→ 移除 a 之後 c 在 1 → 目標 1
    #expect(TabDropResolution.destinationIndex(insertionIndex: 2, from: 0, count: 4) == 1)
    // 插到最後（插入位置 4）→ 目標 3
    #expect(TabDropResolution.destinationIndex(insertionIndex: 4, from: 0, count: 4) == 3)
}

@Test
func dropBackwardNeedsNoAdjustment() {
    #expect(TabDropResolution.destinationIndex(insertionIndex: 0, from: 3, count: 4) == 0)
    #expect(TabDropResolution.destinationIndex(insertionIndex: 1, from: 3, count: 4) == 1)
}

@Test
func dropAtOwnBoundariesIsNoOp() {
    // d（index 3）插到自己之前 (3) 或之後 (4) 都不動
    #expect(TabDropResolution.destinationIndex(insertionIndex: 3, from: 3, count: 4) == nil)
    #expect(TabDropResolution.destinationIndex(insertionIndex: 4, from: 3, count: 4) == nil)
}

@Test
func dropClampsOutOfRange() {
    #expect(TabDropResolution.destinationIndex(insertionIndex: -5, from: 2, count: 4) == 0)
    #expect(TabDropResolution.destinationIndex(insertionIndex: 99, from: 1, count: 4) == 3)
}

@Test
func dropRejectsInvalidSource() {
    #expect(TabDropResolution.destinationIndex(insertionIndex: 1, from: 9, count: 4) == nil)
    #expect(TabDropResolution.destinationIndex(insertionIndex: 1, from: -1, count: 4) == nil)
    #expect(TabDropResolution.destinationIndex(insertionIndex: 1, from: 0, count: 0) == nil)
}

// MARK: - 游標 → 插入位置

@Test
func insertionIndexFromCursor() {
    let midpoints: [CGFloat] = [50, 150, 250]

    #expect(TabDropResolution.insertionIndex(cursorX: 0, boundaries: midpoints) == 0)
    #expect(TabDropResolution.insertionIndex(cursorX: 49, boundaries: midpoints) == 0)
    #expect(TabDropResolution.insertionIndex(cursorX: 51, boundaries: midpoints) == 1)
    #expect(TabDropResolution.insertionIndex(cursorX: 260, boundaries: midpoints) == 3)
    #expect(TabDropResolution.insertionIndex(cursorX: 0, boundaries: []) == 0)
}

// MARK: - 整合：換算 + 實際移動

@MainActor
private func store() -> TabStore {
    TabStore { FakeSurface(frame: .zero) }
}

@MainActor
private func seedAndHosts(_ store: TabStore, _ hosts: [String]) -> [String] {
    for host in hosts {
        store.newTab(url: URL(string: "https://\(host).example")!)
    }
    return store.tabs.map { $0.url.host() ?? "?" }
}

@Test @MainActor
func dragApplyProducesExpectedOrder() {
    let s = store()
    _ = seedAndHosts(s, ["a", "b", "c", "d"])

    // 拖 a 到 c 之前
    let from = 0
    guard let dest = TabDropResolution.destinationIndex(insertionIndex: 2, from: from, count: s.count) else {
        Issue.record("應該要有目標索引")
        return
    }
    s.move(from: from, to: dest)

    #expect(s.tabs.map { $0.url.host() ?? "?" } == ["b.example", "a.example", "c.example", "d.example"])
}

@Test @MainActor
func dragToEndAppendsTab() {
    let s = store()
    _ = seedAndHosts(s, ["a", "b", "c"])
    let id = s.tabs[0].id
    let from = 0
    let activeBefore = s.activeID

    guard let dest = TabDropResolution.destinationIndex(insertionIndex: 3, from: from, count: s.count) else {
        Issue.record("應該要有目標索引")
        return
    }
    s.move(id: id, to: dest)

    #expect(s.tabs.map { $0.url.host() ?? "?" } == ["b.example", "c.example", "a.example"])
    // 移動不應改變 active tab（排序與選中是兩件事）
    #expect(s.activeID == activeBefore)
}
