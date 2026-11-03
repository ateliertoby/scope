import AppKit
import Browser
import CEFContent
import Content

/// 主視窗。
///
/// 佈局（C2，Chrome 式）：
/// ```
/// ┌───────────────────────────┐  ← titlebar（28pt，透明）
/// │ ● ● ●                     │
/// ├───────────────────────────┤  ← 由 titlebarHeight 算出
/// │ [tab] [tab] [tab]      [+]│  ← TabStripView（36pt）
/// ├───────────────────────────┤
/// │                           │
/// │       ContentSurface      │
/// │                           │
/// └───────────────────────────┘
/// ```
/// 位置由 `BrowserRootView.layout()` 手算，**不用 Auto Layout**：
/// 之前用約束把 strip 綁到 `contentLayoutGuide`，frame 正確但實機完全不繪製。
@MainActor
final class BrowserWindowController: NSWindowController, NSMenuItemValidation {

    private static let blankURL = URL(string: "about:blank")!

    private let store: TabStore
    private let surfaceFactory: SurfaceFactory
    private let rootView = BrowserRootView()

    /// 命令面板。provider 每次開啟時重建命令，所以分頁清單永遠是最新的。
    ///
    /// `urlCommand` 是動態的：查詢隨時在變，所以它是一個閉包而不是清單的一部分。
    private lazy var palette: CommandPaletteController = {
        let controller = CommandPaletteController(
            provider: { [weak self] in self?.paletteCommands() ?? [] },
            urlCommand: { [weak self] query in self?.paletteGoToCommand(for: query) }
        )
        controller.onHide = { [weak self] in self?.restoreFocusAfterPalette() }
        return controller
    }()

    /// 選單動作的實作。**放在 window controller，不是 contentView** ——
    /// 詳見 `BrowserRootView` 檔頭的 responder chain 說明。
    private var commands = BrowserCommands()

    /// 選單驗證讀這個，不在 `validateMenuItem` 裡面碰 `TabStore`
    /// （選單驗證是高頻呼叫，而且要在沒有 active tab 時也安全）。
    private var state = BrowserCommandState()

    /// 上一次把鍵盤焦點交給哪個分頁。
    ///
    /// **只在真的切換分頁時才重新交焦點。** `storeDidChange` 也會因為
    /// 「標題更新」「載入完成」而觸發，每次都搶焦點會打斷使用者正在打的字
    /// （尤其是中文選字到一半的時候）。
    private var focusedTabID: UUID?

    private var tabStrip: TabStripView { rootView.tabStrip }
    private var container: ContentContainerView { rootView.contentContainer }

    init() {
        let factory = SurfaceFactory()
        let store = TabStore(makeSurface: { factory.make() })

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Scope"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 420)
        window.center()
        window.setFrameAutosaveName("ScopeMainWindow")

        self.surfaceFactory = factory
        self.store = store

        super.init(window: window)

        window.contentView = rootView
        // 選單動作走 responder chain，所以確保它一定在鏈上。
        window.makeFirstResponder(rootView)
        wire()
        openNewTab()

        // 視窗重新成為 key（由別的 app 切回來、命令面板關閉之後）要把焦點
        // 交還給頁面，否則打字會落在一個看不見的地方。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    // MARK: - 接線

    private func wire() {
        store.onChange = { [weak self] in
            self?.storeDidChange()
        }

        tabStrip.onSelect = { [weak self] id in
            self?.store.activate(id)
        }
        tabStrip.onClose = { [weak self] id in
            self?.store.close(id)
        }
        tabStrip.onNewTab = { [weak self] in
            self?.openNewTab()
        }
        tabStrip.onMove = { [weak self] id, destination in
            self?.store.move(id: id, to: destination)
        }

        rootView.omnibox.onCommit = { [weak self] raw in
            self?.commitOmnibox(raw)
        }
        rootView.omnibox.onCancel = { [weak self] in
            self?.dismissOmnibox()
        }

        commands = BrowserCommands(
            newTab: { [weak self] in self?.openNewTab() },
            closeTab: { [weak self] in
                guard let self, let id = self.store.activeID else { return }
                self.store.close(id)
            },
            reopenClosedTab: { [weak self] in
                self?.store.reopenLastClosed()
            },
            reload: { [weak self] in
                self?.store.activeTab?.surface.reload()
            },
            goBack: { [weak self] in
                self?.store.activeTab?.surface.goBack()
            },
            goForward: { [weak self] in
                self?.store.activeTab?.surface.goForward()
            },
            selectTab: { [weak self] index in
                guard let self, self.store.count > 0 else { return }
                // ⌘9（index 8）語義是「最後一個」，超出範圍就夾到最後。
                let target = index >= self.store.count ? self.store.count - 1 : index
                self.store.activate(at: target)
            },
            nextTab: { [weak self] in
                self?.store.selectNext()
            },
            previousTab: { [weak self] in
                self?.store.selectPrevious()
            },
            showPalette: { [weak self] in
                self?.palette.toggle(relativeTo: self?.window)
            }
        )
    }

    private func storeDidChange() {
        tabStrip.reload(tabs: store.tabs, activeID: store.activeID)
        container.prune(keeping: Set(store.tabs.map(\.id)))

        if let active = store.activeTab {
            container.show(tab: active)
        } else {
            container.hideAll()
        }

        state = BrowserCommandState()
        state.canCloseTab = store.count > 0
        state.canReopenClosedTab = store.canReopenClosed
        state.canReload = store.activeTab != nil
        state.canGoBack = store.activeTab?.surface.canGoBack ?? false
        state.canGoForward = store.activeTab?.surface.canGoForward ?? false
        state.tabCount = store.count

        window?.title = store.activeTab?.title ?? "Scope"

        // 焦點只跟著「分頁切換」，不跟著每一次狀態更新（見 focusedTabID 的註解）。
        if store.activeID != focusedTabID {
            focusActiveContent()
        }
    }

    @objc private func windowDidBecomeKey() {
        focusActiveContent()
    }

    /// 把鍵盤焦點交給目前分頁的內容。
    ///
    /// 內容層可能還沒建立完成（新分頁的非同步建立比這個呼叫更慢），
    /// 排隊的責任在實作那一邊 —— 殼層只表達「現在應該是這個分頁有焦點」。
    private func focusActiveContent() {
        // 網址欄開著的時候不可以搶焦點：使用者正在打字。
        guard !rootView.omnibox.isPresenting else { return }
        guard let tab = store.activeTab else {
            focusedTabID = nil
            return
        }
        focusedTabID = tab.id
        tab.surface.focusContent()
    }

    /// 命令面板收起之後把鍵盤交回頁面。
    ///
    /// `makeKeyAndOrderFront` 只在 app 自己仍然是前台時才做：不加這個條件的話，
    /// 使用者 ⌘-Tab 去別的 app（面板因此失焦收起），我們會把他的視窗叫回來 ——
    /// 那是一個只會在「面板開著時切走」才出現的搶焦點 bug。
    private func restoreFocusAfterPalette() {
        if let window, NSApp.isActive, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        focusActiveContent()
    }

    // MARK: - 網址欄

    /// 顯示網址欄並取得鍵盤（⌘L）。
    ///
    /// 這是 M1 唯一的「打字入口」—— 沒有它，使用者開了一個 browser 卻無處可去。
    /// 原計劃放在 C4，2026-11-01 提前做，因為這是實際使用的第一個阻塞點。
    func presentOmnibox() {
        let url = store.activeTab?.surface.currentURL
        // about:blank 對使用者沒有意義（它其實是內建新分頁頁面），留空。
        let text = (url == nil || url?.absoluteString == "about:blank") ? "" : (url?.absoluteString ?? "")
        rootView.omnibox.present(text: text)
    }

    private func commitOmnibox(_ raw: String) {
        defer { dismissOmnibox() }
        guard let target = OmniboxInput.url(for: raw), let tab = store.activeTab else {
            return
        }
        tab.surface.load(target)
    }

    private func dismissOmnibox() {
        rootView.omnibox.dismiss()
        focusActiveContent()
    }

    /// 診斷用（`SCOPE_OMNIBOX_TEST`）：不必真的按 ⌘L。
    func debugShowOmnibox() { presentOmnibox() }
    func debugTypeInOmnibox(_ text: String) { rootView.omnibox.field.stringValue = text }
    func debugCommitOmnibox() { commitOmnibox(rootView.omnibox.currentText) }
    var debugOmniboxVisible: Bool { rootView.omnibox.isPresenting }

    var tabCount: Int { store.count }

    /// 診斷用：選單驗證看到的狀態。選單 dump 要靠它才分得清
    /// 「狀態錯了」與「dump 沒有重新驗證」。
    var debugCommandState: BrowserCommandState { state }

    /// 診斷用：目前分頁的內容層。焦點測試要比對 first responder 是否在它裡面。
    var debugActiveSurface: (any ContentSurface)? { store.activeTab?.surface }
    var debugActiveIndex: Int? { store.tabs.firstIndex(where: { $0.id == store.activeID }) }

    // MARK: - 選單動作

    @objc func newTab(_ sender: Any?) { commands.newTab() }
    @objc func closeTab(_ sender: Any?) { commands.closeTab() }
    @objc func reopenClosedTab(_ sender: Any?) { commands.reopenClosedTab() }
    @objc func reloadPage(_ sender: Any?) { commands.reload() }
    @objc func goBack(_ sender: Any?) { commands.goBack() }
    @objc func goForward(_ sender: Any?) { commands.goForward() }
    @objc func showCommandPalette(_ sender: Any?) { commands.showPalette() }
    @objc func showOmnibox(_ sender: Any?) { presentOmnibox() }
    @objc func nextTab(_ sender: Any?) { commands.nextTab() }
    @objc func previousTab(_ sender: Any?) { commands.previousTab() }

    @objc func selectTab(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        commands.selectTab(item.tag)
    }

    // MARK: - 選單驗證

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let result = validate(menuItem)
        if ProcessInfo.processInfo.environment["SCOPE_MENU_TRACE"] != nil {
            print("validate: \(menuItem.title) → \(result)"
                  + " (canClose=\(state.canCloseTab) count=\(state.tabCount))")
        }
        return result
    }

    private func validate(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(closeTab(_:)):
            return state.canCloseTab
        case #selector(reopenClosedTab(_:)):
            return state.canReopenClosedTab
        case #selector(reloadPage(_:)):
            return state.canReload
        case #selector(goBack(_:)):
            return state.canGoBack
        case #selector(goForward(_:)):
            return state.canGoForward
        case #selector(nextTab(_:)), #selector(previousTab(_:)):
            return state.tabCount > 1
        case #selector(selectTab(_:)):
            // ⌘9 的 tag 是 8，語義是「最後一個」；其他是絕對位置。
            if menuItem.tag == 8 {
                return state.tabCount > 0
            }
            return menuItem.tag < state.tabCount
        default:
            return true
        }
    }

    // MARK: - 動作

    // MARK: - 命令面板

    /// 命令面板的命令清單。
    ///
    /// **只列出「現在真的做得到」的命令。** 選單可以灰掉一條項目，命令面板不行 ——
    /// 面板裡一條按下去沒反應的命令，看起來就是壞了。所以這裡不是把選單抄一份，
    /// 而是照當下狀態挑。
    private func paletteCommands() -> [CommandItem] {
        var items: [CommandItem] = [
            CommandItem(id: "new-tab", title: "新分頁", keywords: ["new", "tab"], perform: { [weak self] in
                self?.openNewTab()
            })
        ]

        if store.count > 0 {
            items.append(CommandItem(id: "close-tab", title: "關閉分頁",
                                     keywords: ["close", "tab"], perform: { [weak self] in
                guard let self, let id = self.store.activeID else { return }
                self.store.close(id)
            }))
        }

        if store.canReopenClosed {
            items.append(CommandItem(id: "reopen-tab", title: "重開已關閉的分頁",
                                     keywords: ["reopen", "undo"], perform: { [weak self] in
                self?.store.reopenLastClosed()
            }))
        }

        if let surface = store.activeTab?.surface {
            // 上一頁／下一頁只在真的有歷史時出現。這一條同時是 C4 的驗收點：
            // 導航之後清單多一條「上一頁」，就證明選單灰顯用的那個狀態
            // （`canGoBack`）真的跟著 CEF 的導航歷史在動。
            if surface.canGoBack {
                items.append(CommandItem(id: "go-back", title: "上一頁",
                                         keywords: ["back", "上一頁"], perform: { [weak self] in
                    self?.commands.goBack()
                }))
            }
            if surface.canGoForward {
                items.append(CommandItem(id: "go-forward", title: "下一頁",
                                         keywords: ["forward", "下一頁"], perform: { [weak self] in
                    self?.commands.goForward()
                }))
            }
            items.append(CommandItem(id: "reload", title: "重新載入",
                                     keywords: ["reload"], perform: { [weak self] in
                self?.store.activeTab?.surface.reload()
            }))
        }

        if store.count > 1 {
            items.append(CommandItem(id: "previous-tab", title: "上一個分頁",
                                     keywords: ["previous", "tab"], perform: { [weak self] in
                self?.store.selectPrevious()
            }))
            items.append(CommandItem(id: "next-tab", title: "下一個分頁",
                                     keywords: ["next", "tab"], perform: { [weak self] in
                self?.store.selectNext()
            }))
        }

        for (index, tab) in store.tabs.enumerated() {
            items.append(CommandItem(
                id: "switch-tab-\(tab.id.uuidString)",
                title: tab.title,
                subtitle: tab.url.absoluteString,
                keywords: ["分頁", "tab", "\(index + 1)"],
                perform: { [weak self] in
                    self?.store.activate(tab.id)
                }
            ))
        }
        return items
    }

    /// 查詢可以當網址時的那一條「前往 …」。
    ///
    /// 沒有它，在面板打 `example.com` 會得到「沒有符合的命令」—— 一個輸入框
    /// 打了字卻沒有任何出路，是最容易被判定為壞掉的行為。
    private func paletteGoToCommand(for query: String) -> CommandItem? {
        guard let target = PaletteUrlCommand.target(for: query) else { return nil }
        return CommandItem(
            id: "goto-url",
            title: target.title,
            subtitle: target.subtitle,
            perform: { [weak self] in
                self?.store.activeTab?.surface.load(target.url)
            }
        )
    }

    /// 診斷用（`SCOPE_CLOSE_TAB_AFTER`）：關掉目前 active 的分頁，等於按下 ⌘W。
    ///
    /// 為什麼需要它：關分頁會同時動到 CEF 的關閉流程（非同步）與
    /// `ContentContainerView` 的 view 移除（同步），這兩者的順序只有在真的
    /// 走一次 UI 路徑時才會暴露。用 AppleScript 送 ⌘W 在這部機被權限擋掉。
    func debugCloseActiveTab() {
        guard let id = store.activeID else { return }
        store.close(id)
    }

    /// 診斷用：按索引切換分頁（走與 ⌘1–⌘9 相同的 `store.activate`）。
    func debugActivate(index: Int) {
        store.activate(at: index)
    }

    /// 診斷用：按索引關閉分頁。
    ///
    /// 跟 `debugCloseActiveTab` 分開是刻意的：C3 要驗「關掉**非** active 的分頁」，
    /// 那是完全不同的一條路徑 —— active 那個會觸發焦點轉移，非 active 的不會。
    func debugCloseTab(index: Int) {
        guard store.tabs.indices.contains(index) else { return }
        store.close(store.tabs[index].id)
    }

    /// 診斷用：目前分頁的 CEF surface（要用 `debugProbe` 時）。
    var debugActiveCEFSurface: CEFSurface? {
        store.activeTab?.surface as? CEFSurface
    }

    /// 診斷用：取指定索引分頁的 surface。
    ///
    /// 為什麼不是「activate 然後讀 active」：`activate` 之後 `store.activeTab`
    /// 理論上已經換了，但**先取 surface 再 activate** 是一個很容易犯的錯
    /// （C2 第一版就是這樣，結果重載了另一個分頁，而所有數字看起來都合理）。
    /// 直接指定索引，就沒有這個時序陷阱。
    func debugSurface(at index: Int) -> CEFSurface? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].surface as? CEFSurface
    }

    /// 診斷用：所有分頁的 CEF surface（順序與分頁一致）。
    var debugCEFSurfaces: [CEFSurface] {
        store.tabs.compactMap { $0.surface as? CEFSurface }
    }

    /// 診斷用（`SCOPE_DUMP_PALETTE_AFTER`）：開面板以檢查焦點是否落在輸入框。
    func debugShowPalette() {
        palette.show(relativeTo: window)
    }

    /// 診斷用：面板目前顯示的清單（依顯示順序）。
    var debugPaletteItems: [(id: String, title: String, subtitle: String?)] {
        palette.debugItems
    }

    var debugPaletteVisible: Bool { palette.isVisible }

    /// 診斷用：開面板並輸入查詢（不執行）。
    func debugPaletteType(_ query: String) {
        palette.show(relativeTo: window)
        palette.debugSetQuery(query)
    }

    /// 診斷用：執行目前清單的第一條 —— 與使用者按 Enter 走同一條路徑。
    func debugPaletteRunFirst() {
        palette.debugRunFirst()
    }

    /// 診斷用：收起面板（不是 `toggle`，避免依當時狀態而行為不同）。
    func debugHidePalette() {
        palette.hide()
    }

    /// 診斷用：在目前分頁載入網址（走 `ContentSurface.load`，與網址欄同一條路）。
    func debugLoad(_ url: URL) {
        store.activeTab?.surface.load(url)
    }

    /// 診斷用：目前分頁的導航狀態。
    var debugNavigationState: (canGoBack: Bool, canGoForward: Bool, url: String?) {
        let surface = store.activeTab?.surface
        return (surface?.canGoBack ?? false,
                surface?.canGoForward ?? false,
                surface?.currentURL?.absoluteString)
    }

    /// 開新分頁。內部而非 private：`--dump-layout` 要能一次開到 10 個來驗證佈局。
    func openNewTab() {
        openNewTab(url: Self.blankURL)
    }

    /// 以指定網址開分頁。
    ///
    /// 從 `openNewTab()` 拆出來是為了 soak：10 個真實網站要一次開好，而不是
    /// 開 10 個 about:blank 再逐個導航 —— 後者會令「第一個分頁載入完成」
    /// 這個啟動里程碑被誤標。
    func openNewTab(url: URL) {
        let tab = store.newTab(url: url)
        tab.surface.load(url)
    }

    /// 診斷用：所有分頁的狀態快照（soak 的報告要用）。
    struct DebugTabInfo {
        let id: UUID
        let index: Int
        let title: String
        let url: String
        let isLoading: Bool
        let isActive: Bool
        /// CEF 的 browser id（M2 歸因主鍵）。未建立時 0。
        let browserIdentifier: Int
    }

    var debugTabs: [DebugTabInfo] {
        store.tabs.enumerated().map { index, tab in
            DebugTabInfo(id: tab.id,
                         index: index,
                         title: tab.title,
                         url: tab.url.absoluteString,
                         isLoading: tab.isLoading,
                         isActive: tab.id == store.activeID,
                         browserIdentifier: (tab.surface as? CEFSurface)?.browserIdentifier ?? 0)
        }
    }
}
