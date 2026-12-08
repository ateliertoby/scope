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

    /// 某個分頁剛剛被關閉。**在 surface 開始收尾之後、`tabs` 移除之前**呼叫。
    ///
    /// 為甚麼需要它而不是讓殼層在六個 `store.close(id)` 呼叫點各自清理：
    /// 那些呼叫點分散在分頁列的 × 按鈕、⌘W、命令面板、拖出成新視窗、診斷……
    /// 六個地方各寫一次「順便刪掉這個 tab 的快照檔」，總有一天漏一個，
    /// 而症狀是「快照目錄慢慢變大」—— 沒有人會發現，直到磁碟滿。
    ///
    /// 殼層用它刪 `SnapshotStore` 裡屬於這個分頁的 PNG（M3 C2）。
    @ObservationIgnored
    public var onTabClosed: ((UUID) -> Void)?

    /// 某個分頁的主 frame **載入完成**（`surfaceDidFinishLoading`）。
    ///
    /// 為甚麼要這一條：還原（M3 C4）要等「頁面真的載入完」才套用捲動位置與
    /// 收起 snapshot 那一層，而那個時機只有 store 收得到（它是 surface 的
    /// delegate）。殼層若自己監聽，就要再做一次 surface → tab 的對應 ——
    /// 那正是 C2 撞過的「先取 surface 再 activate」時序陷阱。
    @ObservationIgnored
    public var onLoadFinished: ((UUID) -> Void)?

    /// 載入失敗（主 frame）。還原那條路要在這裡放手，而不是等 5 秒逾時。
    @ObservationIgnored
    public var onLoadFailed: ((UUID) -> Void)?

    /// 某個分頁的標題更新了（M4 M1：歷史記錄晚到的標題）。
    @ObservationIgnored
    public var onTitleUpdated: ((UUID) -> Void)?

    /// 某個分頁的主 frame **開始載入**（M4 M2：清掉上一頁的 console 錯誤）。
    @ObservationIgnored
    public var onLoadStarted: ((UUID) -> Void)?

    @ObservationIgnored
    private var closed = ClosedTabStack()

    @ObservationIgnored
    private let makeSurface: @MainActor () -> any ContentSurface

    /// 下載清單。住在 store（而不是窗口）是因為下載比「哪個 tab 在按」長命：
    /// 關掉發起下載的那個分頁不應該令下載消失。
    public let downloads: DownloadCenter

    /// download id → 發起它的 surface。取消時要回頭叫引擎停。
    ///
    /// 完成／取消之後就移除，免得長期佔著已經關掉的 tab 的 surface
    /// （那會令 CEF 的 browser 物件無法釋放）。
    @ObservationIgnored
    private var downloadSurfaces: [UInt32: any ContentSurface] = [:]

    public init(makeSurface: @escaping @MainActor () -> any ContentSurface,
                downloadsDirectory: URL = DownloadCenter.defaultDirectory) {
        self.makeSurface = makeSurface
        self.downloads = DownloadCenter(directory: downloadsDirectory)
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

    public func tab(id: UUID) -> TabModel? {
        tabs.first { $0.id == id }
    }

    // MARK: - 新增

    /// `origin`／`control` 的預設值令既有呼叫者（人類開的分頁）完全不變；
    /// 只有 Agent bridge 的 `POST /tabs`／`POST /window/dock` 會傳 `.agent` 與
    /// `.autopilot`／`.fsd`。
    @discardableResult
    public func newTab(url: URL, select: Bool = true,
                       origin: TabOrigin = .user, control: TabControl = .manual) -> TabModel {
        let tab = TabModel(url: url, control: control, origin: origin, surface: makeSurface())
        tab.surface.delegate = self
        tabs.append(tab)
        if select || activeID == nil {
            activeID = tab.id
        }
        notify()
        return tab
    }

    /// 改掉一個分頁的網址。只給「外部開啟網址時換掉唯一空白分頁」用。
    ///
    /// 為甚麼不是讓殼層直接寫 `tab.url`：tab strip 是由 `onChange` 觸發重畫的，
    /// 直接改值不會發通知，症狀是「頁面已經是新網址，分頁上仍然寫 about:blank」——
    /// 而且重新整理一次就會好，看起來像隨機的顯示問題。
    public func setURL(_ url: URL, for id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        tab.url = url
        tab.title = TabModel.defaultTitle(for: url)
        notify()
    }

    // MARK: - 駕駛權（M5 M1）

    /// 切換一個分頁的駕駛權（Handover／Takeover）。
    ///
    /// **只在真的變了才通知**：人類每一下點擊內容區都可能走到這裡（Takeover 檢查），
    /// 無條件通知會令分頁列與工具列每次點擊都整條重畫。
    /// 回 `nil` 代表分頁不在了。人類開的分頁不可以設成 `fsd`：不改、不通知。
    @discardableResult
    public func setControl(_ control: TabControl, for id: UUID) -> TabModel? {
        guard let tab = tab(id: id) else { return nil }
        if tab.control != control, tab.origin.allows(control) {
            tab.control = control
            notify()
        }
        return tab
    }

    /// 由會話快照建立分頁。surface 由呼叫者提供 —— 只有殼層知道
    /// 「這一個要真的載入、那一個先休眠」。
    ///
    /// **一次建完才通知**：逐個 `restoreTab` 會在過程中出現「第一個分頁是
    /// active、但真正要 active 的是第三個」的中間狀態，而殼層看到那個狀態
    /// 就會去 hydrate 第一個分頁 —— 結果一啟動就多了一個 renderer，
    /// 而畫面上完全看不出來（active 最後是對的），只有進程數不對。
    @discardableResult
    public func restore(_ plan: [SessionRestore.PlanEntry],
                        makeSurface: (SessionRestore.PlanEntry) -> any ContentSurface) -> [TabModel] {
        var created: [TabModel] = []
        var active: UUID?
        for entry in plan {
            let surface = makeSurface(entry)
            surface.delegate = self
            // 恢復出來的休眠分頁要帶住狀態：`hydrate` 由 `tab.hibernated`
            // 讀「醒來之後捲回哪裡」，而那條路與 C3 的休眠完全相同。
            let tab = TabModel(url: entry.url, title: entry.title,
                               hibernated: (surface as? any DormantSurface)?.hibernatedState,
                               surface: surface)
            tabs.append(tab)
            created.append(tab)
            if entry.isActive { active = tab.id }
        }
        guard !created.isEmpty else { return [] }
        activeID = active ?? created.first?.id
        notify()
        return created
    }

    /// 把一個分頁的 surface 換掉（休眠 → 真引擎）。
    ///
    /// **刻意不發通知**：這是 hydrate 的中間步驟，呼叫者要接著用新的
    /// surface 重畫自己。在這裡 notify 會令 `storeDidChange` 重入，而重入點
    /// 正好是「container 仍然掛著舊 view」的中間狀態 —— 症狀是畫面閃一下，
    /// 而閃一下在自動化裡看不出來，只會被使用者當成「這個瀏覽器很卡」。
    ///
    /// 回 `false` 代表分頁已經不在了（使用者在 hydrate 期間關掉了它）。
    @discardableResult
    public func replaceSurface(of id: UUID, with surface: any ContentSurface) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        guard tab.surface !== surface else { return true }
        // 舊的 surface 若已建立引擎，要讓它收尾，否則 renderer 會留在背景。
        let previous = tab.surface
        surface.delegate = self
        tab.surface = surface
        previous.close()
        return true
    }

    // MARK: - 休眠（M3 C3）

    /// 有幾個分頁現在沒有引擎。
    public var dormantCount: Int {
        tabs.filter { $0.surface is any DormantSurface }.count
    }

    /// 把一個分頁交給休眠：記下狀態、換上沒有引擎的 surface、關掉舊引擎。
    ///
    /// 回 `false` 的三個原因各自有 log：
    /// - 分頁不在了（使用者在掃描與動作之間關掉了它）
    /// - 它已經是休眠的（重複動作）
    /// - **它是 active**。這條是防禦性的：政策層（`HibernationPolicy`）已經
    ///   不會挑 active，但 store 這一層若照做，`notify()` 會立刻觸發
    ///   `hydrateActiveTabIfNeeded` 把它拆掉 —— 症狀是「休眠了又馬上醒」，
    ///   在診斷裡看起來像隨機的。政策那一條由單元測試釘住。
    @discardableResult
    public func hibernate(id: UUID,
                          state: HibernatedState,
                          surface: any ContentSurface) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else {
            NSLog("[scope] 休眠：分頁已經不在了（%@）", String(id.uuidString.prefix(8)))
            return false
        }
        guard !(tab.surface is any DormantSurface) else {
            NSLog("[scope] 休眠：這個分頁已經在休眠（%@）", String(id.uuidString.prefix(8)))
            return false
        }
        guard id != activeID else {
            NSLog("[scope] 休眠：拒絕休眠前景分頁（%@）", String(id.uuidString.prefix(8)))
            return false
        }

        let previous = tab.surface
        surface.delegate = self
        tab.surface = surface
        tab.hibernated = state
        tab.isLoading = false
        // 高亮隨 renderer 一起消失。查詢字保留（下次 ⌘F 用），但 `n/m` 與
        // 「第幾個」一定要清 —— 留著就是一個看起來很確定的錯答案。
        // bar 也當成關掉：喚醒時頁面沒有高亮，bar 卻寫 `3/17`，使用者會以為
        // 搜尋結果還在。
        tab.find.close()
        previous.close()
        // 這裡要通知（與 `replaceSurface` 相反）：分頁列要換上「休眠」的標記，
        // 面板要把這一列由「量不到」改成「休眠中」。
        notify()
        return true
    }

    /// 把休眠分頁換回真引擎。**不發通知** —— 理由與 `replaceSurface` 相同。
    ///
    /// `makeSurface` 收的是休眠狀態（C4 要用它做 `scrollTo` 與 snapshot 顯示）。
    /// 回 `false` 代表分頁已經不在了。
    @discardableResult
    public func wake(id: UUID,
                     makeSurface: (HibernatedState?) -> any ContentSurface) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        let state = tab.hibernated
        let surface = makeSurface(state)
        surface.delegate = self
        let previous = tab.surface
        tab.surface = surface
        tab.hibernated = nil
        // 休眠的 surface 沒有引擎，`close()` 是空的（預設實作），
        // 但照樣叫 —— 日後若有「休眠時仍然佔住某些資源」的實作，這裡就是
        // 唯一會漏掉的地方。
        previous.close()
        return true
    }

    /// 現在這一刻的會話快照（給持久化用）。
    ///
    /// 只取「重建得回來」的五樣東西：次序（陣列本身就是次序）、網址、標題、
    /// 哪一個是 active、捲到哪裡。`isLoading`、find bar 狀態、下載進度**不存**
    /// —— 存了就會在下次啟動時假裝還在跑。
    ///
    /// `scrollY` 由呼叫者提供：位置住在殼層（頁面回報與離開前台時的讀取），
    /// 而 `TabStore` 不應該知道那些通道。回 `nil` 代表「不知道」，這裡寫 0
    /// —— 資料庫那一欄是 `NOT NULL`，而「回到頂部」比「一個猜出來的位置」好。
    public func sessionSnapshot(cleanExit: Bool,
                                scrollY: (TabModel) -> Double?) -> SessionSnapshot {
        SessionSnapshot(
            tabs: tabs.map { tab in
                SessionTab(url: tab.url, title: tab.title, isActive: tab.id == activeID,
                           scrollY: scrollY(tab) ?? 0)
            },
            cleanExit: cleanExit,
            savedAt: Date()
        )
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
        // 通知在移除之後（呼叫者看到的是「已經關了」的狀態），但帶著 id ——
        // 因為「哪一個」正是它需要的資訊，而陣列已經沒有它了。
        onTabClosed?(id)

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
        var closedIDs: [UUID] = []
        for (idx, tab) in tabs.enumerated().reversed() where tab.id != id {
            closed.push(ClosedTabRecord(url: tab.url, title: tab.title, index: idx))
            tab.surface.close()
            closedIDs.append(tab.id)
        }
        tabs.removeAll { $0.id != id }
        activeID = id
        notify()
        // 逐個通知。`closeOthers` 一次關掉的可能有 9 個分頁，每個都有自己的
        // 快照檔 —— 只通知一次（不帶 id）會令另外 8 個檔永遠留在磁碟上。
        for closedID in closedIDs { onTabClosed?(closedID) }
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
        onLoadStarted?(tab.id)
    }

    public func surfaceDidFinishLoading(_ surface: any ContentSurface) {
        guard let tab = tab(for: surface) else { return }
        tab.isLoading = false
        sync(tab, from: surface)
        notify()
        // 通知放在 `notify()` **之後**：殼層收到時 UI 已經是「載入完成」的
        // 狀態，而它會在同一個回呼裡換走 surface 那一層。
        onLoadFinished?(tab.id)
    }

    public func surfaceDidUpdateTitle(_ surface: any ContentSurface) {
        guard let tab = tab(for: surface) else { return }
        sync(tab, from: surface)
        notify()
        onTitleUpdated?(tab.id)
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
        onLoadFailed?(tab.id)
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

    // MARK: - 下載

    /// 引擎問「這次下載存去哪裡」。
    ///
    /// 回 `nil` 代表取消。這裡刻意**不**在找不到 tab 時仍然放行 ——
    /// 一個不屬於任何 tab 的下載沒有地方顯示，寫了檔使用者也不知道
    /// 它從哪裡來。
    public func surface(_ surface: any ContentSurface, destinationFor download: DownloadStart) -> URL? {
        guard let tab = tab(for: surface) else {
            NSLog("[scope] 下載來自未知的分頁，已取消（%@）", download.suggestedName)
            return nil
        }
        downloads.ensureDirectory()
        let item = downloads.begin(id: download.id, tabID: tab.id,
                                   suggestedName: download.suggestedName)
        downloadSurfaces[download.id] = surface
        return URL(fileURLWithPath: item.destination)
    }

    /// 引擎回報進度。
    public func surface(_ surface: any ContentSurface, didUpdate download: DownloadUpdate) {
        let current = downloads.item(id: download.id)?.phase
        let next = Self.phase(for: download.phaseHint, current: current)
        downloads.update(id: download.id,
                         receivedBytes: download.receivedBytes,
                         totalBytes: download.totalBytes,
                         speed: next == .inProgress || next == .cancelling ? download.speed : -1,
                         phase: next)
        if next.isTerminal {
            if next != .completed {
                // 取消／失敗：把半個檔案清掉。只刪在我們的下載目錄裡面、
                // 而且是**這個**下載報過的路徑 —— 見 `removeResidue`。
                removeResidue(id: download.id, reportedPath: download.currentPath)
            }
            downloadSurfaces.removeValue(forKey: download.id)
        }
    }

    /// 使用者按「取消」。
    public func cancelDownload(id: UInt32) {
        guard downloads.item(id: id) != nil else { return }
        downloads.markCancelling(id: id)
        guard let surface = downloadSurfaces[id] else {
            // 沒有 surface 可叫（例如 tab 已經關掉）：直接當已取消。
            // 停在「正在取消…」而永遠不動，比誠實地寫「已取消」更差。
            downloads.update(id: id, receivedBytes: downloads.item(id: id)?.receivedBytes ?? 0,
                             totalBytes: downloads.item(id: id)?.totalBytes ?? -1,
                             speed: -1, phase: .cancelled)
            removeResidue(id: id, reportedPath: "")
            return
        }
        surface.cancelDownload(id: id)
    }

    /// 刪掉一次下載留下的檔案。
    ///
    /// 三個路徑都要試，因為「引擎說它寫在哪」與「我們叫它寫在哪」可以不同：
    /// 進行中 Chromium 寫 `<目的地>.crdownload`，取消之後它**通常**自己刪，
    /// 但「通常」不是保證 —— 而殘骸正是這一節存在的原因。
    ///
    /// **安全邊界**：只刪 `downloads.directory` 裡面的東西。CEF 回報的
    /// `GetFullPath()` 是引擎給的字串，我們不應該無條件相信它指去哪裡；
    /// 一個 bug 就變成「刪使用者其他檔案」。
    private func removeResidue(id: UInt32, reportedPath: String) {
        guard let item = downloads.item(id: id) else { return }
        let root = downloads.directory.standardizedFileURL.path
        var candidates = [item.destination, item.destination + ".crdownload"]
        if !reportedPath.isEmpty {
            candidates.append(reportedPath)
            candidates.append(reportedPath + ".crdownload")
        }
        for path in Set(candidates) {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            guard standardized.hasPrefix(root + "/") else {
                NSLog("[scope] 不下載目錄內的路徑，拒絕刪除：%@", path)
                continue
            }
            guard FileManager.default.fileExists(atPath: standardized) else { continue }
            do {
                try FileManager.default.removeItem(atPath: standardized)
                NSLog("[scope] 已清除下載殘骸：%@", (standardized as NSString).lastPathComponent)
            } catch {
                NSLog("[scope] 清除下載殘骸失敗 %@：%@", standardized, "\(error)")
            }
        }
    }

    /// 把引擎的三個 bool 映射成我們的 phase。
    ///
    /// `inProgress` 要保留 `.cancelling`：我們已經送出 Cancel，但引擎可能
    /// 再送一兩次「還在寫」。若照抄成 `inProgress`，UI 的「正在取消…」
    /// 會閃回「下載中」，看起來像取消沒有生效。
    ///
    /// `nonisolated`：這是純函數，而單元測試要在 actor 外面驗它的優先次序。
    nonisolated static func phase(for hint: DownloadPhaseHint,
                                  current: DownloadPhase?) -> DownloadPhase {
        switch hint {
        case .completed: return .completed
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .inProgress: return current == .cancelling ? .cancelling : .inProgress
        }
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
