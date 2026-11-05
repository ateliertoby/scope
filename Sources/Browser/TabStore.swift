import Content
import Foundation
import Observation

/// tab 集合的唯一真相來源。
///
/// 刻意不含任何 AppKit 依賴（除了 `ContentSurface` 協定本身）：所有操作都是
/// 純資料變換，所以可以用單元測試鎖死語義，早於任何 UI 出現。
@Observable
@MainActor
public final class TabStore {

    public private(set) var tabs: [TabModel] = []
    public private(set) var activeID: UUID?

    /// 給 AppKit 視圖用的「整條重畫」通知。
    ///
    /// 刻意不用 `withObservationTracking`：AppKit 的 tab strip 需要的是
    /// 「有東西變了，重畫整條」，不是細粒度 diff。細粒度追蹤留給 SwiftUI 面板。
    @ObservationIgnored
    public var onChange: (() -> Void)?

    /// 某個分頁的搜尋結果更新了。
    ///
    /// **不走 `onChange`**：搜尋結果在打字時一秒來幾次，而 `onChange` 會令
    /// 整條 tab strip 重畫。重畫不是錯，但它是「每打一個字閃一下」的來源，
    /// 而 tab strip 上根本沒有搜尋相關的東西可以更新。
    @ObservationIgnored
    public var onFindChange: ((UUID) -> Void)?

    @ObservationIgnored
    private var closed = ClosedTabStack()

    @ObservationIgnored
    private let makeSurface: @MainActor () -> any ContentSurface

    public init(makeSurface: @escaping @MainActor () -> any ContentSurface) {
        self.makeSurface = makeSurface
    }

    // MARK: - 讀取

    public var activeTab: TabModel? {
        guard let activeID else { return nil }
        return tabs.first { $0.id == activeID }
    }

    public var count: Int { tabs.count }

    public func index(of id: UUID) -> Int? {
        tabs.firstIndex { $0.id == id }
    }

    // MARK: - 新增

    @discardableResult
    public func newTab(url: URL, select: Bool = true) -> TabModel {
        let tab = TabModel(url: url, surface: makeSurface())
        tab.surface.delegate = self
        tabs.append(tab)
        if select || activeID == nil {
            activeID = tab.id
        }
        notify()
        return tab
    }

    // MARK: - 關閉

    /// 關閉後若關的是 active tab，右邊接手；右邊沒有就左邊接手（Safari 行為）。
    public func close(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[idx]
        closed.push(ClosedTabRecord(url: tab.url, title: tab.title, index: idx))
        // 先讓 surface 開始收尾（CEF 是非同步關閉），再把它從陣列移除。
        // 只移除不移交關閉的話，renderer 進程會一直活著。
        tab.surface.close()
        tabs.remove(at: idx)

        if activeID == id {
            if tabs.isEmpty {
                activeID = nil
            } else if idx < tabs.count {
                activeID = tabs[idx].id
            } else {
                activeID = tabs[tabs.count - 1].id
            }
        }
        notify()
    }

    public func closeOthers(keeping id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        for (idx, tab) in tabs.enumerated().reversed() where tab.id != id {
            closed.push(ClosedTabRecord(url: tab.url, title: tab.title, index: idx))
            tab.surface.close()
        }
        tabs.removeAll { $0.id != id }
        activeID = id
        notify()
    }

    // MARK: - 切換

    public func activate(_ id: UUID) {
        guard activeID != id, tabs.contains(where: { $0.id == id }) else { return }
        activeID = id
        notify()
    }

    public func activate(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        activate(tabs[index].id)
    }

    public func selectNext() { step(by: 1) }
    public func selectPrevious() { step(by: -1) }

    private func step(by delta: Int) {
        guard !tabs.isEmpty,
              let activeID,
              let idx = tabs.firstIndex(where: { $0.id == activeID })
        else { return }
        let n = tabs.count
        let next = ((idx + delta) % n + n) % n
        self.activeID = tabs[next].id
        notify()
    }

    // MARK: - 排序

    /// 把 `from` 位置的 tab 移到 `to`。
    ///
    /// 語義（寫死，並由單元測試鎖住）：先移除來源元素，再插入到
    /// **移除後陣列**的索引 `to`（範圍 0...count-1，超出會被夾住）。
    /// 這是整個專案最容易出 off-by-one 的地方。
    public func move(from: Int, to: Int) {
        guard tabs.indices.contains(from) else { return }
        let destination = min(max(to, 0), tabs.count - 1)
        guard destination != from else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: destination)
        notify()
    }

    public func move(id: UUID, to: Int) {
        guard let idx = index(of: id) else { return }
        move(from: idx, to: to)
    }

    // MARK: - 重開

    @discardableResult
    public func reopenLastClosed() -> Bool {
        guard let record = closed.pop() else { return false }
        let tab = TabModel(url: record.url, title: record.title, surface: makeSurface())
        tab.surface.delegate = self
        let idx = min(record.index, tabs.count)
        tabs.insert(tab, at: idx)
        activeID = tab.id
        // 重開的是**新的** surface，不是復活舊的：CEF 的 browser 一旦關閉就不能重用。
        // 所以要把原本的網址真的載入一次，否則重開得到一張白紙。
        tab.surface.load(record.url)
        notify()
        return true
    }

    public var canReopenClosed: Bool { !closed.isEmpty }

    // MARK: -

    private func notify() {
        onChange?()
    }
}

// MARK: - 內容層回報

/// surface 是 tab 的「引擎端」，它只知道自己是誰，不知道自己在第幾個 tab。
/// 所以由 store 做這一層對應 —— 這也是唯一正確的地方：只有 store 同時持有
/// 兩邊（`TabModel` 與 `surface`）。
extension TabStore: ContentSurfaceDelegate {

    public func surfaceDidStartLoading(_ surface: any ContentSurface) {
        guard let tab = tab(for: surface) else { return }
        tab.isLoading = true
        notify()
    }

    public func surfaceDidFinishLoading(_ surface: any ContentSurface) {
        guard let tab = tab(for: surface) else { return }
        tab.isLoading = false
        sync(tab, from: surface)
        notify()
    }

    public func surfaceDidUpdateTitle(_ surface: any ContentSurface) {
        guard let tab = tab(for: surface) else { return }
        sync(tab, from: surface)
        notify()
    }

    public func surfaceDidUpdateURL(_ surface: any ContentSurface) {
        guard let tab = tab(for: surface) else { return }
        sync(tab, from: surface)
        notify()
    }

    public func surfaceDidFail(_ surface: any ContentSurface, error: any Error) {
        guard let tab = tab(for: surface) else { return }
        tab.isLoading = false
        notify()
    }

    /// 頁面要求開新分頁（`target="_blank"`、`window.open()`）或右鍵「在新分頁開啟」。
    ///
    /// 這裡刻意與 `openNewTab(url:)` 走同一條路：`newTab(url:select:)` 建一個
    /// 全新的 surface 再載入。**不是**把原 surface 搬過去 —— CEF 的 browser
    /// 綁死在建立時的父視窗，搬不了。
    ///
    /// 沒有「網址是空字串就忽略」的守衛，因為那個情況到不了這裡：
    /// `URL(string: "")` 是 nil（Foundation 不接受空字串），所以引擎那一層
    /// 已經先把它擋掉。加一條永遠不會執行的守衛，只會令人以為它保護了甚麼。
    public func surface(_ surface: any ContentSurface, requestOpenNewTab url: URL, foreground: Bool) {
        let tab = newTab(url: url, select: foreground)
        tab.surface.load(url)
    }

    /// 頁內搜尋結果。**逐 tab**：由 store 做 surface → tab 的對應，
    /// 因為只有 store 同時持有兩邊。
    public func surface(_ surface: any ContentSurface, didFind result: FindResult) {
        guard let tab = tab(for: surface) else { return }
        // `apply` 會丟掉上一個查詢遲到的結果。被丟掉就不通知，
        // 免得 UI 重畫一個沒有變的畫面。
        guard tab.find.apply(result) else { return }
        onFindChange?(tab.id)
    }

    private func tab(for surface: any ContentSurface) -> TabModel? {
        // 用 identity（===）而不是 id：surface 沒有 id，而同一時間
        // 一個 surface 只會屬於一個 tab。
        tabs.first { $0.surface === surface }
    }

    private func sync(_ tab: TabModel, from surface: any ContentSurface) {
        if let url = surface.currentURL, url != tab.url {
            tab.url = url
        }
        if let title = surface.title, !title.isEmpty, title != tab.title {
            tab.title = title
        }
    }
}
