import AppKit
import Foundation
import Testing

import Content
@testable import Browser

// MARK: - 輔助

@MainActor
private func makeStore() -> TabStore {
    TabStore { FakeSurface(frame: .zero) }
}

@MainActor
private func seed(_ store: TabStore, _ hosts: [String]) {
    for host in hosts {
        store.newTab(url: URL(string: "https://\(host).example")!)
    }
}

@MainActor
private func hosts(_ store: TabStore) -> [String] {
    store.tabs.map { $0.url.host() ?? "?" }
}

private let sampleURL = URL(string: "https://example.com/start")!

// MARK: - 新增

@Test @MainActor
func newTabAppendsAndSelects() {
    let store = makeStore()
    let first = store.newTab(url: sampleURL)
    #expect(store.count == 1)
    #expect(store.activeID == first.id)

    let second = store.newTab(url: sampleURL)
    #expect(store.tabs.map(\.id) == [first.id, second.id])
    #expect(store.activeID == second.id)
}

@Test @MainActor
func newTabWithoutSelectKeepsActive() {
    let store = makeStore()
    let first = store.newTab(url: sampleURL)
    store.newTab(url: sampleURL, select: false)
    #expect(store.count == 2)
    #expect(store.activeID == first.id)
}

@Test @MainActor
func newTabSelectsWhenNothingActive() {
    let store = makeStore()
    let tab = store.newTab(url: sampleURL, select: false)
    #expect(store.activeID == tab.id)
}

// MARK: - 關閉

@Test @MainActor
func closeActiveSelectsRightNeighbour() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    store.activate(store.tabs[1].id)

    store.close(store.tabs[1].id)

    #expect(hosts(store) == ["a.example", "c.example"])
    #expect(store.activeTab?.url.host() == "c.example")
}

@Test @MainActor
func closeLastActiveSelectsLeftNeighbour() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    store.activate(store.tabs[2].id)

    store.close(store.tabs[2].id)

    #expect(store.activeTab?.url.host() == "b.example")
}

@Test @MainActor
func closeOnlyTabLeavesNoActive() {
    let store = makeStore()
    seed(store, ["a"])

    store.close(store.tabs[0].id)

    #expect(store.tabs.isEmpty)
    #expect(store.activeID == nil)
    #expect(store.activeTab == nil)
}

@Test @MainActor
func closeInactiveKeepsActive() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    let activeBefore = store.tabs[2].id
    store.activate(activeBefore)

    store.close(store.tabs[0].id)

    #expect(store.activeID == activeBefore)
    #expect(hosts(store) == ["b.example", "c.example"])
}

@Test @MainActor
func closeUnknownIDIsIgnored() {
    let store = makeStore()
    seed(store, ["a"])
    store.close(UUID())
    #expect(store.count == 1)
}

@Test @MainActor
func closeOthersKeepsOnlyTarget() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    let keep = store.tabs[1].id

    store.closeOthers(keeping: keep)

    #expect(store.count == 1)
    #expect(store.activeID == keep)
}

// MARK: - 排序（最容易出 off-by-one，逐條鎖死）

@Test @MainActor
func moveForward() {
    let store = makeStore()
    seed(store, ["a", "b", "c", "d"])

    store.move(from: 0, to: 2)

    #expect(hosts(store) == ["b.example", "c.example", "a.example", "d.example"])
}

@Test @MainActor
func moveBackward() {
    let store = makeStore()
    seed(store, ["a", "b", "c", "d"])

    store.move(from: 3, to: 0)

    #expect(hosts(store) == ["d.example", "a.example", "b.example", "c.example"])
}

@Test @MainActor
func moveAdjacentSwap() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])

    store.move(from: 1, to: 2)

    #expect(hosts(store) == ["a.example", "c.example", "b.example"])
}

@Test @MainActor
func moveToSelfIsNoOp() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    var notifications = 0
    store.onChange = { notifications += 1 }

    store.move(from: 1, to: 1)

    #expect(hosts(store) == ["a.example", "b.example", "c.example"])
    #expect(notifications == 0)
}

@Test @MainActor
func moveClampsOutOfRange() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])

    store.move(from: 0, to: 99)

    #expect(hosts(store) == ["b.example", "c.example", "a.example"])
}

@Test @MainActor
func moveIgnoresInvalidSource() {
    let store = makeStore()
    seed(store, ["a", "b"])

    store.move(from: 5, to: 0)

    #expect(hosts(store) == ["a.example", "b.example"])
}

@Test @MainActor
func moveByIdentifier() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    let id = store.tabs[2].id

    store.move(id: id, to: 0)

    #expect(hosts(store) == ["c.example", "a.example", "b.example"])
}

// MARK: - 切換

@Test @MainActor
func selectNextWrapsAround() {
    let store = makeStore()
    seed(store, ["a", "b"])
    store.activate(store.tabs[1].id)

    store.selectNext()

    #expect(store.activeTab?.url.host() == "a.example")
}

@Test @MainActor
func selectPreviousWrapsAround() {
    let store = makeStore()
    seed(store, ["a", "b"])
    store.activate(store.tabs[0].id)

    store.selectPrevious()

    #expect(store.activeTab?.url.host() == "b.example")
}

@Test @MainActor
func activateUnknownIDIsIgnored() {
    let store = makeStore()
    seed(store, ["a"])
    let before = store.activeID

    store.activate(UUID())

    #expect(store.activeID == before)
}

@Test @MainActor
func activateByIndex() {
    let store = makeStore()
    seed(store, ["a", "b"])

    store.activate(at: 0)

    #expect(store.activeTab?.url.host() == "a.example")
}

// MARK: - 重開

@Test @MainActor
func reopenRestoresPositionAndTitle() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    let closing = store.tabs[1]
    store.close(closing.id)

    let didReopen = store.reopenLastClosed()

    #expect(didReopen)
    #expect(hosts(store) == ["a.example", "b.example", "c.example"])
    #expect(store.activeTab?.url.host() == "b.example")
}

@Test @MainActor
func reopenReturnsFalseWhenNothingClosed() {
    let store = makeStore()
    seed(store, ["a"])

    #expect(store.reopenLastClosed() == false)
    #expect(store.canReopenClosed == false)
}

@Test @MainActor
func reopenIsLastInFirstOut() {
    let store = makeStore()
    seed(store, ["a", "b", "c"])
    store.close(store.tabs[0].id)   // a
    store.close(store.tabs[1].id)   // c（此時為 index 1）

    store.reopenLastClosed()
    #expect(store.activeTab?.url.host() == "c.example")

    store.reopenLastClosed()
    #expect(store.activeTab?.url.host() == "a.example")
}

// MARK: - 通知

@Test @MainActor
func onChangeFiresOnEveryMutation() {
    let store = makeStore()
    var count = 0
    store.onChange = { count += 1 }

    let tab = store.newTab(url: sampleURL)
    store.activate(tab.id)
    store.close(tab.id)

    // newTab + close = 2；activate 同一個已 active 的 tab 不應通知
    #expect(count == 2)
}
