import Content
import Foundation
import Observation

/// tab 集合的唯一真相來源。
@Observable
@MainActor
public final class TabStore {

    public private(set) var tabs: [TabModel] = []
    public private(set) var activeID: UUID?

    /// 給 AppKit 視圖的「整條重畫」通知。
    @ObservationIgnored
    public var onChange: (() -> Void)?

    /// 某個分頁的搜尋結果更新了。**不走 `onChange`**：打字時次數頻密，不應該重畫整條 tab strip。
    @ObservationIgnored
    public var onFindChange: ((UUID) -> Void)?

    /// 某個分頁剛剛被關閉，在它離開 `tabs` **之後**呼叫。殼層用它刪掉該分頁的快照檔。
    @ObservationIgnored
    public var onTabClosed: ((UUID) -> Void)?

    /// 某個分頁的主 frame 載入完成；還原流程據此套用捲動位置與收起 snapshot。
    @ObservationIgnored
    public var onLoadFinished: ((UUID) -> Void)?

    /// 主 frame 載入失敗；還原流程要在這裡放手，不等逾時。
    @ObservationIgnored
    public var onLoadFailed: ((UUID) -> Void)?

    /// 標題更新了（可能晚於載入完成）。
    @ObservationIgnored
    public var onTitleUpdated: ((UUID) -> Void)?

    /// 主 frame 開始載入。
    @ObservationIgnored
    public var onLoadStarted: ((UUID) -> Void)?

    @ObservationIgnored
    private var closed = ClosedTabStack()

    @ObservationIgnored
    private let makeSurface: @MainActor () -> any ContentSurface

    /// 住在 store：關掉發起下載的分頁不會令下載消失。
    public let downloads: DownloadCenter

    /// download id → 發起它的 surface（取消時用）。結束後要移除，否則 CEF 的 browser 無法釋放。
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

    /// 只有 Agent bridge（`POST /tabs`、`POST /window/dock`）會傳 `.agent` 與 `.autopilot`／`.fsd`。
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

    /// 只給「外部開啟網址時換掉唯一空白分頁」用。直接寫 `tab.url` 不會通知重畫。
    public func setURL(_ url: URL, for id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        tab.url = url
        tab.title = TabModel.defaultTitle(for: url)
        notify()
    }

    // MARK: - 駕駛權

    /// 切換駕駛權（Handover／Takeover）。只在真的變了才通知。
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

    /// 由會話快照建立分頁，surface 由呼叫者提供。
    /// **全部建完才通知**：中間狀態的 active 是錯的，會令殼層多載入一個分頁。
    @discardableResult
    public func restore(_ plan: [SessionRestore.PlanEntry],
                        makeSurface: (SessionRestore.PlanEntry) -> any ContentSurface) -> [TabModel] {
        var created: [TabModel] = []
        var active: UUID?
        for entry in plan {
            let surface = makeSurface(entry)
            surface.delegate = self
            // 休眠分頁要帶住狀態，醒來之後由它決定捲回哪裡。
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

    /// 把一個分頁的 surface 換掉。**不發通知**：這是 hydrate 的中間步驟，通知會重入 `storeDidChange`。
    /// 回 `false` 代表分頁已經不在了。
    @discardableResult
    public func replaceSurface(of id: UUID, with surface: any ContentSurface) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        guard tab.surface !== surface else { return true }
        // 舊的 surface 要收尾，否則 renderer 會留在背景。
        let previous = tab.surface
        surface.delegate = self
        tab.surface = surface
        previous.close()
        return true
    }

    // MARK: - 休眠

    public var dormantCount: Int {
        tabs.filter { $0.surface is any DormantSurface }.count
    }

    /// 記下狀態、換上沒有引擎的 surface、關掉舊引擎。
    /// 分頁不在、已經休眠、或**它是 active** 時回 `false`（休眠 active 會立刻被喚醒）。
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
        // 高亮隨 renderer 一起消失，`n/m` 也要清掉；查詢字保留。
        tab.find.close()
        previous.close()
        // 與 `replaceSurface` 相反，這裡要通知：分頁列與面板要顯示休眠標記。
        notify()
        return true
    }

    /// 把休眠分頁換回真引擎。**不發通知**，理由與 `replaceSurface` 相同。回 `false` 代表分頁已經不在了。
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
        previous.close()
        return true
    }

    /// 給持久化用的快照，只取重建得回來的欄位。`scrollY` 回 `nil`（未知）時寫 0（頂部）。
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

    /// 關的是 active 時由右邊接手；右邊沒有就左邊接手。
    public func close(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[idx]
        closed.push(ClosedTabRecord(url: tab.url, title: tab.title, index: idx))
        // 先讓 surface 收尾再移除，否則 renderer 進程會一直活著。
        tab.surface.close()
        tabs.remove(at: idx)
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
        // 逐個通知：每個分頁都有自己的快照檔要清。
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

    /// 先移除來源元素，再插入到**移除後陣列**的索引 `to`（超出 `0...count-1` 會被夾住）。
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
        // CEF 的 browser 關閉後不能重用，要用新的 surface 重新載入。
        tab.surface.load(record.url)
        notify()
        return true
    }

    public var canReopenClosed: Bool { !closed.isEmpty }

    private func notify() {
        onChange?()
    }
}

// MARK: - 內容層回報

/// 只有 store 同時持有 `TabModel` 與 `surface`，所以由它做對應。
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
        // 在 `notify()` **之後**：殼層收到時 UI 已經是「載入完成」的狀態。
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

    /// 一律建一個全新的 surface 再載入：CEF 的 browser 綁死在建立時的父視窗，搬不了。
    public func surface(_ surface: any ContentSurface, requestOpenNewTab url: URL, foreground: Bool) {
        let tab = newTab(url: url, select: foreground)
        tab.surface.load(url)
    }

    public func surface(_ surface: any ContentSurface, didFind result: FindResult) {
        guard let tab = tab(for: surface) else { return }
        // `apply` 會丟掉上一個查詢遲到的結果；被丟掉就不通知。
        guard tab.find.apply(result) else { return }
        onFindChange?(tab.id)
    }

    private func tab(for surface: any ContentSurface) -> TabModel? {
        tabs.first { $0.surface === surface }
    }

    // MARK: - 下載

    /// 回 `nil` 代表取消。不屬於任何 tab 的下載一律拒絕：沒有地方顯示。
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
                // 取消／失敗：清掉半個檔案（見 `removeResidue`）。
                removeResidue(id: download.id, reportedPath: download.currentPath)
            }
            downloadSurfaces.removeValue(forKey: download.id)
        }
    }

    public func cancelDownload(id: UInt32) {
        guard downloads.item(id: id) != nil else { return }
        downloads.markCancelling(id: id)
        guard let surface = downloadSurfaces[id] else {
            // 沒有 surface 可叫（tab 已經關掉）：直接當已取消，免得永遠停在「正在取消…」。
            downloads.update(id: id, receivedBytes: downloads.item(id: id)?.receivedBytes ?? 0,
                             totalBytes: downloads.item(id: id)?.totalBytes ?? -1,
                             speed: -1, phase: .cancelled)
            removeResidue(id: id, reportedPath: "")
            return
        }
        surface.cancelDownload(id: id)
    }

    /// 刪掉一次下載留下的檔案（目的地、`.crdownload`、引擎回報的路徑）。
    /// **安全邊界**：引擎回報的路徑不可信，只刪 `downloads.directory` 裡面的東西。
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

    /// 取消送出之後引擎可能再送「還在寫」，所以 `inProgress` 要保留 `.cancelling`。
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
