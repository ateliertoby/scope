import AppKit
import Browser
import CEFContent
import Content

/// 瀏覽器視窗。佈局由 `BrowserRootView.layout()` 計算。`NSWindow` 不持有 controller，由 `WindowManager` 持有。
@MainActor
final class BrowserWindowController: NSWindowController, NSMenuItemValidation {

    /// 只有 primary 讀寫 `session.db`；schema 沒有視窗這一維，兩個視窗都寫會互相覆蓋（見 `WindowManager`）。
    enum WindowMode {
        case primary
        case secondary
    }

    private static let blankURL = URL(string: "about:blank")!

    private static let frameAutosaveName = "ScopeMainWindow"

    private let mode: WindowMode
    private let store: TabStore
    private let surfaceFactory: SurfaceFactory
    private let rootView = BrowserRootView()

    /// **恢復完成之後**才開始追蹤變更。
    private let session: SessionCoordinator

    let snapshots: SnapshotStore

    /// 每個分頁離開前台那一刻的畫面；休眠時才截會截到別的分頁（見 `FrameCache`）。
    private let frames = FrameCache()

    private let scrolls: ScrollRegistry

    /// 會話恢復的 active 分頁：載入完成之後要捲回的位置。沒有 overlay，所以不放進 `pendingWakes`。
    private var pendingRestoreScroll: [UUID: Double] = [:]
    /// 正在等讀回的會話恢復。同一個分頁的 `pageDidFinishLoading` 會來兩次。
    private var restoreScrollInFlight: Set<UUID> = []

    private var activity: [UUID: TabActivity] = [:]

    /// 用來認出剛剛離開前台的分頁。
    private var lastActiveID: UUID?

    /// 正在喚醒的分頁。可以同時有多個；切走不會取消已經建立的引擎。
    private var pendingWakes: [UUID: PendingWake] = [:]

    /// 最近 40 次還原的時序（診斷用）。
    private(set) var wakeTraces: [WakeTrace] = []
    /// 累計還原次數。`wakeTraces` 有上限，判斷有沒有新的要用這個。
    private(set) var wakeTraceTotal = 0

    /// 還原的結果，成功與放手分開計。
    private(set) var wakeShownCount = 0
    private(set) var wakeAbandonedCount = 0
    private(set) var lastWakeAbandonReason: String?

    /// 前台分頁被休眠的次數。**應該永遠是 0**，獨立於政策計數，用來抓 `isActive` 判斷錯誤。
    private(set) var activeHibernationCount = 0

    private struct PendingWake {
        var trace: WakeTrace
        var surface: (any ContentSurface)?
        /// nil = 不知道（不是 0）。
        var scrollTarget: Double?
        var timeout: DispatchWorkItem?
    }

    private enum WakeOutcome {
        case shown
        case abandoned(String)
    }

    /// **只有 primary 會啟動**。
    private(set) lazy var hibernation = HibernationCoordinator(worker: self)

    /// 引擎答不出來時四個守衛用的答案。產品永遠是 `.unknown`（＝不休眠）。
    var hibernationUnansweredVerdict: GuardVerdict = .unknown

    /// 產品永遠是 `true`。只量休眠機制的診斷會關掉，免得分頁在量完之前就睡著。
    var hibernationUsesEngineAnswers = true

    /// provider 每次開啟時重建命令；`urlCommand` 隨查詢變，所以是閉包。
    private lazy var palette: CommandPaletteController = {
        let controller = CommandPaletteController(
            provider: { [weak self] in self?.paletteCommands() ?? [] },
            urlCommand: { [weak self] query in self?.paletteGoToCommand(for: query) }
        )
        controller.onHide = { [weak self] in self?.restoreFocusAfterPalette() }
        return controller
    }()

    /// **放在 window controller，不是 contentView**（見 `BrowserRootView`）。
    private var commands = BrowserCommands()

    private var state = BrowserCommandState()

    /// 上一次把焦點交給哪個分頁。**只在切換分頁時才重新交焦點**：標題更新也搶會打斷輸入法組字。
    private var focusedTabID: UUID?

    /// 已見過的 download id。只在有新下載時自動開面板，否則使用者關不掉它。
    private var seenDownloadIDs: Set<UInt32> = []

    /// `nil` = 取消或還沒選過。
    private(set) var lastShareChoice: String?

    /// 觀察層的**唯一擁有者**：排空是消費性的，面板與診斷各自排空會互相搶事件。
    private(set) lazy var observation = ObservationFeed()

    private(set) lazy var agentContext = AgentContextProvider(
        store: store,
        scrolls: scrolls,
        observation: { [weak self] in self?.observation },
        window: { [weak self] in self?.window },
        content: { [weak self] in self?.rootView.contentContainer },
        closeTab: { [weak self] id in self?.closeTab(id: id) },
        applyViewport: { [weak self] profile, tab, resizeWindow in
            self?.applyViewport(profile, to: tab, resizeWindow: resizeWindow)
        },
        autopilotTabCount: { WindowManager.shared.autopilotTabCount }
    )

    /// 進入手機視口之前的 frame；`nil` = 視窗沒有被手機視口縮過。
    private var savedDesktopFrame: NSRect?
    /// ⌥⌘M 切到手機視口時用的機型。
    private var lastMobileProfile: ViewportProfile = .preset(.iphone)

    /// 測試會換上自己的時鐘。
    var fsdTakeoverGate = FSDTakeoverGate()
    private var fsdDisarmWork: DispatchWorkItem?

    private var tabStrip: TabStripView { rootView.tabStrip }
    private var container: ContentContainerView { rootView.contentContainer }

    init(mode: WindowMode = .primary) {
        let factory = SurfaceFactory()
        let store = TabStore(makeSurface: { factory.make() })
        let scrolls = ScrollRegistry()
        let session = SessionCoordinator(path: Self.sessionPath(),
                                         enabled: mode == .primary && Self.sessionEnabled) { [store, scrolls] in
            // 休眠分頁的位置在 `HibernatedState`（registry 那一份已被 `take` 走）。
            store.sessionSnapshot(cleanExit: false) { tab in
                tab.hibernated?.scrollY ?? scrolls.value(for: tab.id)
            }
        }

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
        window.minSize = NSSize(width: ViewportWindowSizing.minimumWidth,
                                height: ViewportWindowSizing.minimumHeight)
        window.center()
        // 只有主視窗記住位置，否則 secondary 會疊在主視窗上。
        if mode == .primary {
            window.setFrameAutosaveName(Self.frameAutosaveName)
        }

        self.mode = mode
        self.surfaceFactory = factory
        self.store = store
        self.session = session
        self.scrolls = scrolls
        self.snapshots = SnapshotStore(directory: SnapshotStore.defaultDirectory())

        super.init(window: window)

        window.contentView = rootView
        // 確保選單動作的 responder chain 一開始就完整。
        window.makeFirstResponder(rootView)
        wire()
        if mode == .primary {
            restoreSession()
            // 冷啟動的網址可能在視窗存在之前就到。要在 `restoreSession()` 之後接手，才知道有沒有空白分頁可以換掉。
            attachOpenURLs()
        }
        // 恢復之後才追蹤，否則會寫入恢復到一半的清單。
        session.startTracking()
        // 令啟動後甚麼都沒做就 crash 也留下一個會話。
        session.noteChange()
        startObservation()
        if mode == .primary {
            hibernation.start()
        }

        // 視窗重新成為 key 時把焦點交還頁面。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshToolbar),
            name: PinCoordinator.didChangeNotification,
            object: nil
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
        // 接在工廠，三個引擎建立點（新分頁、喚醒、會話恢復）才不會漏。
        surfaceFactory.decorate = { [weak self] surface in
            (surface as? CEFSurface)?.scrollReportHandler = { [weak self] surface, raw in
                self?.noteScrollReport(surface, raw: raw)
            }
            (surface as? CEFSurface)?.consoleMessageHandler = { [weak self] surface, level, message, source, line in
                self?.agentContext.noteConsole(surface, level: level, message: message,
                                               source: source, line: line)
            }
            surface.onDevToolsEvent = { [weak self, weak surface] method, params in
                guard let self, let surface else { return }
                self.agentContext.noteDevToolsEvent(surface, method: method, params: params)
            }
            (surface as? CEFSurface)?.pinEventHandler = { surface, payload in
                PinCoordinator.shared.handlePinEvent(from: surface, payload: payload)
            }
        }

        store.onChange = { [weak self] in
            self?.storeDidChange()
        }
        store.onTabClosed = { [weak self] id in
            self?.snapshots.deleteAll(for: id)
            self?.frames.discard(for: id)
            self?.scrolls.discard(for: id)
            self?.agentContext.tabClosed(id)
            self?.activity[id] = nil
            self?.pendingRestoreScroll[id] = nil
            // 還原到一半被關掉：overlay 與 trace 一起收掉。
            self?.finishWake(id, outcome: .abandoned("分頁在還原途中被關閉"))
        }

        store.onLoadFinished = { [weak self] id in
            self?.pageDidFinishLoading(id)
        }
        store.onLoadFailed = { [weak self] id in
            self?.finishWake(id, outcome: .abandoned("載入失敗"))
        }
        store.onTitleUpdated = { [weak self] id in
            self?.recordHistory(for: id, titleOnly: true)
        }
        store.onLoadStarted = { [weak self] id in
            self?.agentContext.navigationStarted(id)
        }
        agentContext.onErrorCountChanged = { [weak self] id in
            guard let self, id == self.store.activeID else { return }
            self.rootView.toolbar.setErrorCount(self.agentContext.devTools.errorCount(for: id))
        }

        tabStrip.onSelect = { [weak self] id in
            self?.store.activate(id)
        }
        tabStrip.onClose = { [weak self] id in
            self?.closeTab(id: id)
        }
        tabStrip.onNewTab = { [weak self] in
            self?.openNewTab()
        }
        tabStrip.onMove = { [weak self] id, destination in
            self?.store.move(id: id, to: destination)
        }
        // 與「系統開啟網址」走同一條政策，同一個網址才會有一致的結果。
        tabStrip.onOpenDroppedURLs = { [weak self] urls in
            self?.open(urls: urls)
        }
        tabStrip.onDragOutTab = { [weak self] id, point in
            self?.moveTabToNewWindow(id, at: point)
        }

        rootView.omnibox.onCommit = { [weak self] raw in
            self?.commitOmnibox(raw)
        }
        rootView.omnibox.onCancel = { [weak self] in
            self?.dismissOmnibox()
        }
        rootView.omnibox.onQueryChanged = { [weak self] query in
            guard let self else { return }
            self.rootView.omnibox.showSuggestions(self.session.searchHistory(query: query))
        }

        rootView.toolbar.onBack = { [weak self] in self?.commands.goBack() }
        rootView.toolbar.onForward = { [weak self] in self?.commands.goForward() }
        rootView.toolbar.onReloadOrStop = { [weak self] in
            guard let tab = self?.store.activeTab else { return }
            if tab.isLoading { tab.surface.stopLoading() } else { self?.commands.reload() }
        }
        rootView.toolbar.onTogglePinMode = { [weak self] in self?.togglePinMode(nil) }
        rootView.toolbar.onToggleObservationPanel = { [weak self] in self?.toggleObservationPanel(nil) }
        rootView.toolbar.onToggleAutopilot = { [weak self] in
            self?.controlButtonClicked()
        }

        rootView.toolbar.onToggleViewport = { [weak self] in self?.toggleMobileViewport(nil) }
        rootView.toolbar.onSelectViewportPreset = { [weak self] profile in
            guard let self, let tab = self.store.activeTab else { return }
            self.applyViewport(profile, to: tab)
        }
        rootView.toolbar.onOpenDevTools = { [weak self] in self?.showDevTools(nil) }
        rootView.toolbar.onToggleViewportLandscape = { [weak self] in
            guard let self, let tab = self.store.activeTab, !tab.viewport.isDesktop else { return }
            self.applyViewport(tab.viewport.toggledLandscape(), to: tab)
        }

        rootView.findBar.onQueryChange = { [weak self] text in
            self?.findQueryChanged(text)
        }
        rootView.findBar.onNext = { [weak self] in
            self?.findStep(forward: true)
        }
        rootView.findBar.onPrevious = { [weak self] in
            self?.findStep(forward: false)
        }
        rootView.findBar.onClose = { [weak self] in
            self?.closeFindBar()
        }

        // **只在還是 active tab 時更新 UI**：背景分頁的結果不屬於畫面上的 bar。
        store.onFindChange = { [weak self] id in
            guard let self, id == self.store.activeID else { return }
            self.refreshFindBar()
            self.activateFirstMatchIfNeeded()
        }

        rootView.downloadsStore.onCancel = { [weak self] id in
            self?.store.cancelDownload(id: id)
        }
        rootView.downloadsStore.onReveal = { [weak self] id in
            guard let self, let item = self.store.downloads.item(id: id) else { return }
            self.revealDownload(item)
        }
        rootView.downloadsStore.onClearFinished = { [weak self] in
            self?.store.downloads.clearFinished()
        }
        rootView.downloadsStore.onClose = { [weak self] in
            self?.rootView.setDownloadsPanelVisible(false)
        }
        store.downloads.onChange = { [weak self] in
            self?.downloadsChanged()
        }

        commands = BrowserCommands(
            newTab: { [weak self] in self?.openNewTab() },
            closeTab: { [weak self] in
                guard let self, let id = self.store.activeID else { return }
                self.closeTab(id: id)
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
                // ⌘9（index 8）是「最後一個」。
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

    // MARK: - 觀測層

    /// **取樣常駐**，面板只是顯示；否則剛打開面板時沒有基線可比。
    private func startObservation() {
        // `SCOPE_OBS_OFF=1`：整個觀測層不啟動，給 A/B 量測做對照組。
        if ProcessInfo.processInfo.environment["SCOPE_OBS_OFF"] != nil {
            print("[obs] 觀測層已停用（SCOPE_OBS_OFF=1）：不取樣、不排空、不聚合")
            return
        }

        observation.tabsProvider = { [weak self] in self?.debugTabs ?? [] }
        observation.onSnapshot = { [weak self] snapshot in
            self?.applyObservation(snapshot)
        }

        let panelStore = rootView.observationStore
        panelStore.onClose = { [weak self] in self?.setObservationPanelVisible(false) }
        panelStore.onSelectTab = { [weak self] id in self?.store.activate(id) }

        observation.start()
    }

    private func applyObservation(_ snapshot: ObservationFeed.Snapshot) {
        let started = DispatchTime.now().uptimeNanoseconds
        let store = rootView.observationStore
        store.apply(snapshot)
        if rootView.isObservationPanelVisible {
            rootView.observationPanel.layoutSubtreeIfNeeded()
        }
        let dataElapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        store.noteUpdateDuration(dataElapsed)

        // 由 tick 到主執行緒再次空閒，包含 SwiftUI 延後的繪製。
        // 也包含 CEF 訊息泵等工作，所以只可以與「面板關著」的樣本相減。
        let visible = rootView.isObservationPanelVisible
        DispatchQueue.main.async { [weak store, weak self] in
            guard let store, let self else { return }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            store.noteSettledDuration(elapsed)
            self.costLog.append((milliseconds: elapsed, panelVisible: visible))
            if self.costLog.count > 300 { self.costLog.removeFirst(self.costLog.count - 300) }
        }
    }

    /// 連同當時面板是否開著，兩組相減才是面板的成本。
    private(set) var costLog: [(milliseconds: Double, panelVisible: Bool)] = []

    func setObservationPanelVisible(_ visible: Bool) {
        guard visible != rootView.isObservationPanelVisible else { return }
        rootView.setObservationPanelVisible(visible)
        refreshToolbar()
        if visible {
            rootView.observationStore.panelOpened()
            // 不等下一個 tick。
            observation.refreshNow()
        } else {
            focusActiveContent()
        }
    }

    private func storeDidChange() {
        // **次序不能變**：先截舊分頁（`container.show` 之後就截到新的一頁），
        // 再喚醒新的 active，最後才重畫容器。
        captureLeavingTabIfNeeded()
        noteActivity()
        hydrateActiveTabIfNeeded()
        tabStrip.reload(tabs: store.tabs, activeID: store.activeID)
        container.sync(store.tabs)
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
        // 免得舊分頁的網址殘留在輸入框裡。
        if store.activeID != lastActiveID, rootView.omnibox.isPresenting {
            if window?.firstResponder === rootView.omnibox.field.currentEditor() {
                window?.makeFirstResponder(nil)
            }
            rootView.omnibox.dismiss()
        }
        // 切走、關掉或已經不是 FSD：按過的第一下作廢。
        if store.activeID != lastActiveID || store.activeTab?.control != .fsd {
            disarmFSDTakeover()
        }
        refreshToolbar()

        // 焦點只跟著分頁切換（見 `focusedTabID`）。
        if store.activeID != focusedTabID {
            syncFindBarForActiveTab()
            focusActiveContent()
        }

        session.noteChange()
        lastActiveID = store.activeID
    }

    @objc private func windowDidBecomeKey() {
        focusActiveContent()
    }

    /// 內容層可能還沒建立完成；排隊由 surface 負責。
    private func focusActiveContent() {
        // 使用者正在打字，不可以搶焦點。
        guard !rootView.omnibox.isPresenting else { return }
        guard !rootView.findBar.isEditing else { return }
        guard let tab = store.activeTab else {
            focusedTabID = nil
            return
        }
        focusedTabID = tab.id
        tab.surface.focusContent()
    }

    /// 命令面板收起之後把鍵盤交回頁面。
    /// 只在 app 仍是前台時才 `makeKeyAndOrderFront`，否則 ⌘-Tab 切走時會把視窗叫回來。
    private func restoreFocusAfterPalette() {
        if let window, NSApp.isActive, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        focusActiveContent()
    }

    // MARK: - 網址欄

    func presentOmnibox() {
        rootView.omnibox.present(text: displayURLForActiveTab())
    }

    /// `about:blank` 留空。
    private func displayURLForActiveTab() -> String {
        guard let url = store.activeTab?.surface.currentURL,
              url.absoluteString != "about:blank" else { return "" }
        return url.absoluteString
    }

    /// 冪等，可以多叫。
    @objc private func refreshToolbar() {
        let surface = store.activeTab?.surface
        rootView.omnibox.setDisplayURL(displayURLForActiveTab())
        rootView.toolbar.update(
            canGoBack: surface?.canGoBack ?? false,
            canGoForward: surface?.canGoForward ?? false,
            isLoading: store.activeTab?.isLoading ?? false,
            isPinModeActive: surface.map { PinCoordinator.shared.isActive($0) } ?? false,
            isObservationVisible: rootView.isObservationPanelVisible,
            control: store.activeTab?.control ?? .manual,
            fsdTakeoverArmed: store.activeTab.map { fsdTakeoverGate.isArmed(for: $0.id) } ?? false,
            viewport: store.activeTab?.viewport ?? .desktop,
            errorCount: store.activeID.map { agentContext.devTools.errorCount(for: $0) } ?? 0
        )
    }

    // MARK: - 手機視口

    @objc func toggleMobileViewport(_ sender: Any?) {
        guard let tab = store.activeTab else { return NSSound.beep() }
        applyViewport(tab.viewport.isDesktop ? lastMobileProfile : .desktop, to: tab)
    }

    /// 只有前景分頁才動視窗。
    func applyViewport(_ profile: ViewportProfile, to tab: TabModel, resizeWindow: Bool = true) {
        tab.viewport = profile
        if !profile.isDesktop { lastMobileProfile = profile }
        tab.surface.setViewportEmulation(profile.emulation)
        if resizeWindow, tab.id == store.activeID {
            fitWindow(to: profile)
        }
        refreshToolbar()
    }

    func applyViewportToActiveTab(_ profile: ViewportProfile) {
        guard let tab = store.activeTab else { return }
        applyViewport(profile, to: tab, resizeWindow: false)
    }

    /// 停靠之前呼叫，**一定要在 `setFrame` 之前**：手機視口要記住停靠前的 frame。
    func prepareForDocking(viewport: ViewportProfile?) {
        guard let viewport else { return }
        if viewport.isDesktop {
            // 停靠的位置就是新的桌面位置，舊的作廢。
            _ = endMobileFrame()
        } else {
            beginMobileFrame()
        }
    }

    private func beginMobileFrame() {
        guard let window, savedDesktopFrame == nil else { return }
        savedDesktopFrame = window.frame
        // 手機尺寸不可以寫進 autosave，否則在手機視口按 ⌘Q，下次啟動就是很窄的桌面視窗。
        if mode == .primary { window.setFrameAutosaveName("") }
    }

    /// 回傳進入手機視口之前的 frame。
    private func endMobileFrame() -> NSRect? {
        guard let frame = savedDesktopFrame else { return nil }
        savedDesktopFrame = nil
        // 設定 autosave name 可能會套用存檔的 frame，呼叫者要在這之後才 `setFrame`。
        if mode == .primary { window?.setFrameAutosaveName(Self.frameAutosaveName) }
        return frame
    }

    private func fitWindow(to profile: ViewportProfile) {
        // 全螢幕的尺寸由系統管，只模擬、不動視窗。
        guard let window, !window.styleMask.contains(.fullScreen) else { return }

        if profile.isDesktop {
            guard let frame = endMobileFrame() else { return }
            window.setFrame(frame, display: true)
            return
        }

        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        beginMobileFrame()
        let chromeHeight = window.frame.height - window.contentLayoutRect.height
            + TabStripView.height + NavigationToolbarView.height
        window.setFrame(
            ViewportWindowSizing.targetWindowFrame(current: window.frame, visibleScreen: visible,
                                                   chromeHeight: chromeHeight, viewport: profile,
                                                   anchorLeftEdge: true),
            display: true)
    }

    /// 由 `ScopeApplication.sendEvent` 呼叫；回 `true` = 事件已被吃掉。判斷在 `AutopilotTakeover`。
    func handleUserInputTakeover(for event: NSEvent) -> Bool {
        guard let tab = store.activeTab, tab.control.isAgentControlled else { return false }
        let content = rootView.contentContainer
        let isPointer = event.type == .leftMouseDown || event.type == .rightMouseDown
            || event.type == .otherMouseDown || event.type == .scrollWheel
        let decision = AutopilotTakeover.decide(
            type: event.type,
            keyCode: event.type == .keyDown ? event.keyCode : 0,
            modifiers: event.modifierFlags,
            isRepeat: event.type == .keyDown && event.isARepeat,
            control: tab.control,
            clickInContent: isPointer && AutopilotTakeover.isClick(event, inside: content),
            focusInContent: !isPointer && AutopilotTakeover.isFocus(in: window, inside: content),
            fsdTakeoverArmed: fsdTakeoverGate.isArmed(for: tab.id))
        switch decision {
        case .ignore:
            return false
        case .swallow:
            return true
        case .armTakeover:
            armFSDTakeover(.escape, for: tab.id)
            return true
        case .takeover(let consume):
            store.setControl(.manual, for: tab.id)
            return consume
        }
    }

    // MARK: - 駕駛切換鈕與 FSD 接管確認

    private func controlButtonClicked() {
        guard let tab = store.activeTab else { return }
        switch tab.control {
        case .manual:
            store.setControl(.autopilot, for: tab.id)
        case .autopilot:
            store.setControl(.manual, for: tab.id)
        case .fsd:
            if fsdTakeoverGate.isArmed(for: tab.id) {
                // `storeDidChange` 會順便 disarm。
                store.setControl(.manual, for: tab.id)
            } else {
                armFSDTakeover(.toolbar, for: tab.id)
            }
        }
    }

    private func armFSDTakeover(_ source: FSDTakeoverGate.Source, for id: UUID) {
        disarmFSDTakeover()
        fsdTakeoverGate.arm(source, for: id)
        // 用這一下自己的時限：按鈕仍是橙色就代表再按一下仍有效。
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.disarmFSDTakeover()
                self?.refreshToolbar()
            }
        }
        fsdDisarmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + source.timeout, execute: work)
        refreshToolbar()
    }

    /// 冪等；不重畫工具列。
    private func disarmFSDTakeover() {
        fsdDisarmWork?.cancel()
        fsdDisarmWork = nil
        fsdTakeoverGate.disarm()
    }

    private func closeTab(id: UUID) {
        store.close(id)
        // 最後一個分頁被關掉就關視窗。只在視窗顯示中才關，不影響無頭單元測試。
        if store.count == 0, let window, window.isVisible {
            window.performClose(nil)
        }
    }

    private func commitOmnibox(_ raw: String) {
        defer { dismissOmnibox() }
        guard let target = OmniboxInput.url(for: raw) else {
            return
        }
        if let tab = store.activeTab {
            tab.surface.load(target)
        } else {
            openNewTab(url: target)
        }
    }

    private func recordHistory(for id: UUID, titleOnly: Bool) {
        guard let tab = store.tabs.first(where: { $0.id == id }),
              let url = tab.surface.currentURL else { return }
        let title = tab.surface.title ?? ""
        if titleOnly {
            session.updateHistoryTitle(url: url, title: title)
        } else {
            session.recordHistory(url: url, title: title)
        }
    }

    @objc func togglePinMode(_ sender: Any?) {
        guard let surface = store.activeTab?.surface else { return NSSound.beep() }
        PinCoordinator.shared.togglePinMode(for: surface, in: window)
    }

    @objc func showDevTools(_ sender: Any?) {
        store.activeTab?.surface.showDevTools()
    }

    private func dismissOmnibox() {
        rootView.omnibox.dismiss()
        focusActiveContent()
    }

    /// 診斷用：不必真的按 ⌘F。
    func debugShowFindBar() { showFindBar(nil) }
    func debugTypeInFindBar(_ text: String) {
        rootView.findBar.field.stringValue = text
        findQueryChanged(text)
    }
    func debugFindNext() { findStep(forward: true) }
    func debugFindPrevious() { findStep(forward: false) }
    func debugCloseFindBar() { closeFindBar() }
    var debugFindBarVisible: Bool { rootView.findBar.isPresenting }
    var debugFindSummary: String { rootView.findBar.debugSummary }
    var debugFindFocused: Bool { rootView.findBar.isEditing }
    var debugActiveFind: FindState { store.activeTab?.find ?? FindState() }
    var debugFindQuery: String { rootView.findBar.currentQuery }
    func debugTabFindCount(at index: Int) -> Int? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].find.matchCount
    }
    /// 診斷用：不同分頁的內容 view 是同一個 class，所以要比身分。
    var debugFocusIdentities: String {
        let responder = window?.firstResponder.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let contents = (0..<store.count).map { index -> String in
            let view = (store.tabs[index].surface as? CEFSurface)?.debugContentResponderView
            let id = view.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
            return "\(index):\(id)"
        }
        return "responder=\(responder) contents=\(contents.joined(separator: " "))"
    }

    var debugFocusDescription: String {
        guard let responder = window?.firstResponder else { return "nil" }
        let name = String(describing: type(of: responder))
        let content = debugActiveCEFSurface?.debugContentResponderView
        return name + (responder === content ? "（就是內容 view）" : "（不是內容 view）")
    }

    /// 用「內容 view 或它的子孫」判斷：CEF 的 `GetWindowHandle()` 只是 view 樹的根。
    var debugFocusIsInContent: Bool {
        guard let content = debugActiveCEFSurface?.debugContentResponderView,
              let responder = window?.firstResponder else { return false }
        if responder === content { return true }
        guard let view = responder as? NSView else { return false }
        return view.isDescendant(of: content)
    }

    /// 診斷用：first responder 往上到 contentView 的祖先鏈。
    var debugFocusAncestry: String {
        guard let responder = window?.firstResponder as? NSView else {
            return window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        }
        var chain: [String] = []
        var current: NSView? = responder
        while let view = current, chain.count < 12 {
            var label = String(describing: type(of: view))
            if view === debugActiveCEFSurface?.debugContentResponderView { label += "★" }
            chain.append(label)
            if view === window?.contentView { break }
            current = view.superview
        }
        return chain.joined(separator: " ← ")
    }

    /// 診斷用：不必真的按 ⌘L。
    func debugShowOmnibox() { presentOmnibox() }
    func debugTypeInOmnibox(_ text: String) { rootView.omnibox.field.stringValue = text }
    func debugCommitOmnibox() { commitOmnibox(rootView.omnibox.currentText) }
    var debugOmniboxVisible: Bool { rootView.omnibox.isPresenting }

    var tabCount: Int { store.count }

    var debugCommandState: BrowserCommandState { state }

    var debugActiveTab: TabModel? { store.activeTab }

    var debugActiveSurface: (any ContentSurface)? { store.activeTab?.surface }

    // MARK: - 診斷：視圖

    var debugTabStrip: TabStripView { rootView.tabStrip }
    var debugContentContainer: ContentContainerView { rootView.contentContainer }
    var debugRootView: BrowserRootView { rootView }

    /// 診斷斷言這個布林，不看資料庫：`SCOPE_SESSION_OFF=1` 之下所有視窗都沒有打開資料庫。
    var debugIsSessionOwner: Bool { mode == .primary }
    var debugActiveIndex: Int? { store.tabs.firstIndex(where: { $0.id == store.activeID }) }

    // MARK: - 下載（⌥⌘L）

    @objc func toggleDownloadsPanel(_ sender: Any?) {
        rootView.setDownloadsPanelVisible(!rootView.isDownloadsPanelVisible)
    }

    private func downloadsChanged() {
        let items = store.downloads.items
        rootView.downloadsStore.apply(items)

        let ids = Set(items.map(\.id))
        if !ids.subtracting(seenDownloadIDs).isEmpty {
            rootView.setDownloadsPanelVisible(true)
        }
        seenDownloadIDs = ids
    }

    /// 檔案不存在（取消／失敗）就開資料夾。
    private func revealDownload(_ item: Download) {
        if FileManager.default.fileExists(atPath: item.destination) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.destination)])
        } else {
            NSWorkspace.shared.open(store.downloads.directory)
        }
    }

    var debugDownloads: [Download] { store.downloads.items }
    var debugDownloadsDirectory: URL { store.downloads.directory }
    var debugDownloadsPanelVisible: Bool { rootView.isDownloadsPanelVisible }
    func debugToggleDownloadsPanel() { toggleDownloadsPanel(nil) }
    func debugCancelDownload(id: UInt32) { store.cancelDownload(id: id) }

    // MARK: - 頁內搜尋（⌘F）

    /// 與用量面板相反，find bar **一定要搶焦點**：使用者接下來要打字。
    @objc func showFindBar(_ sender: Any?) {
        guard let tab = store.activeTab else { return }
        tab.find.isOpen = true
        rootView.findBar.present(query: tab.find.query)
        if !tab.find.query.isEmpty {
            // 上一次的高亮可能已隨導航消失，所以重新搜尋。
            tab.find.beginSearch(tab.find.query)
            tab.surface.find(tab.find.query, forward: true, findNext: false)
        }
        refreshFindBar()
    }

    private func findQueryChanged(_ text: String) {
        guard let tab = store.activeTab else { return }
        tab.find.isOpen = true
        tab.find.beginSearch(text)
        if text.isEmpty {
            // 清空輸入框 = 取消高亮，但**不關 bar**。
            tab.surface.stopFinding()
            refreshFindBar()
            return
        }
        // `findNext: false` 重啟搜尋；此時 ordinal 是 0（見 `activateFirstMatchIfNeeded`）。
        tab.surface.find(text, forward: true, findNext: false)
        refreshFindBar()
    }

    /// `findNext: true` 才是在同一個搜尋裡跳；傳 false 會永遠停在第一個。
    private func findStep(forward: Bool) {
        guard let tab = store.activeTab, tab.find.canStep else { return }
        tab.surface.find(tab.find.query, forward: forward, findNext: true)
    }

    /// 關掉 bar 並**清掉高亮**。
    func closeFindBar() {
        if let tab = store.activeTab {
            tab.surface.stopFinding()
            tab.find.close()
        }
        rootView.findBar.dismiss()
        window?.makeFirstResponder(rootView)
        focusActiveContent()
    }

    @objc func findNext(_ sender: Any?) { findStep(forward: true) }
    @objc func findPrevious(_ sender: Any?) { findStep(forward: false) }

    /// 新搜尋的 `activeMatchOrdinal` 是 0，要補一次 `findNext` 才會有 `1/N`。
    /// 每次搜尋只補一次，否則 highlight 會不斷由頭跳。
    private func activateFirstMatchIfNeeded() {
        guard let tab = store.activeTab else { return }
        if tab.find.needsActivation {
            tab.find.noteActivationSent()
            tab.surface.find(tab.find.query, forward: true, findNext: true)
            scheduleActivationRetry(for: tab.id)
        }
    }

    /// 補送的 `findNext` 可能被 Chromium 吃掉，ordinal 仍是 0 就再試（上限見 `canRetryActivation`）。
    private func scheduleActivationRetry(for tabID: UUID) {
        activationRetryToken += 1
        let token = activationRetryToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.activationRetryToken == token,
                      let tab = self.store.tabs.first(where: { $0.id == tabID }),
                      tab.find.canRetryActivation
                else { return }
                NSLog("[scope] find：補啟動沒有生效（ordinal 仍然 0），重試第 %d 次",
                      tab.find.activationAttempts + 1)
                tab.find.noteActivationSent()
                tab.surface.find(tab.find.query, forward: true, findNext: true)
                self.refreshFindBar()
                self.scheduleActivationRetry(for: tabID)
            }
        }
    }

    /// 遞增後舊的排程會放棄，不會對新的搜尋補送 `findNext`。
    private var activationRetryToken = 0

    private func refreshFindBar() {
        guard let tab = store.activeTab else { return }
        rootView.findBar.update(query: tab.find.query, summary: tab.find.summary)
    }

    /// 顯示那一頁自己的搜尋狀態。**不重跑搜尋**，否則 `3/17` 會變回 `1/17`。
    private func syncFindBarForActiveTab() {
        guard let tab = store.activeTab else {
            rootView.findBar.dismiss()
            return
        }
        if tab.find.isOpen {
            if !rootView.findBar.isPresenting {
                rootView.findBar.present(query: tab.find.query)
            }
            refreshFindBar()
        } else {
            rootView.findBar.dismiss()
        }
    }

    // MARK: - 選單動作

    @objc func newTab(_ sender: Any?) { commands.newTab() }
    @objc func closeTab(_ sender: Any?) { commands.closeTab() }
    @objc func reopenClosedTab(_ sender: Any?) { commands.reopenClosedTab() }
    @objc func reloadPage(_ sender: Any?) { commands.reload() }
    @objc func stopLoading(_ sender: Any?) { store.activeTab?.surface.stopLoading() }
    @objc func goBack(_ sender: Any?) { commands.goBack() }
    @objc func goForward(_ sender: Any?) { commands.goForward() }
    @objc func showCommandPalette(_ sender: Any?) { commands.showPalette() }
    @objc func showOmnibox(_ sender: Any?) { presentOmnibox() }
    @objc func toggleObservationPanel(_ sender: Any?) {
        setObservationPanelVisible(!rootView.isObservationPanelVisible)
    }

    @objc func exportReport(_ sender: Any?) {
        presentExportPanel()
    }

    func presentExportPanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ReportExport.suggestedFilename()
        panel.canCreateDirectories = true
        panel.message = "匯出用量報告（.md 或 .json）"
        panel.prompt = "匯出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportReport(to: url)
    }

    /// 診斷與腳本也走這一條。
    @discardableResult
    func exportReport(to url: URL) -> ReportDocument? {
        guard let document = ReportExport.document(from: observation) else {
            presentExportFailure("還沒有任何樣本 —— 開幾個頁面，等一秒再試。")
            return nil
        }
        do {
            try ReportExport.write(document, to: url)
            return document
        } catch {
            presentExportFailure("寫入失敗：\(error.localizedDescription)")
            return nil
        }
    }

    private func presentExportFailure(_ message: String) {
        print("[report] \(message)")
        // `SCOPE_EXPORT_REPORT` 是無人的，彈窗會令腳本卡死。
        guard ProcessInfo.processInfo.environment["SCOPE_EXPORT_REPORT"] == nil else { return }
        let alert = NSAlert()
        alert.messageText = "匯出失敗"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
    // MARK: - 分享

    /// 用自己的 `NSMenu` 而不是 `NSSharingServicePicker`：後者可能完全不顯示，而且沒有錯誤。
    @objc func sharePage(_ sender: Any?) {
        presentShareMenu()
    }

    /// 診斷用：`nil` = 沒有分享過。
    private(set) var lastShareItems: [ShareItem]?

    /// 選單存活期間的持有者；也給診斷讀。
    private(set) var lastShareMenu: NSMenu?

    /// 選單項的 `tag` 是索引。
    private var shareServices: [NSSharingService] = []

    /// 建立但**不顯示**（`popUp` 會阻塞到選單關閉）。`nil` = 這一頁沒有東西可以分享。
    func makeShareMenu() -> NSMenu? {
        guard let tab = store.activeTab, SharePayload.canShare(url: tab.url) else {
            return nil
        }

        let items = SharePayload.items(url: tab.url, title: tab.title)
        lastShareItems = items

        let menu = NSMenu(title: "分享")
        // 每一項都自己指定 target，不需要 AppKit 驗證。
        menu.autoenablesItems = false

        // 系統的服務清單裡沒有「拷貝連結」。
        let copy = NSMenuItem(title: "拷貝連結", action: #selector(copyShareLink(_:)), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        menu.addItem(.separator())

        // `sharingServices` 已 deprecated，但替代的 `standardShareMenuItem` 拿不到服務清單。
        let shared: [Any] = [tab.url]
        shareServices = NSSharingService.sharingServices(forItems: shared)
            .filter { $0.canPerform(withItems: shared) }

        for (index, service) in shareServices.enumerated() {
            let item = NSMenuItem(title: service.title,
                                  action: #selector(performShareService(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.image = service.image
            item.tag = index
            menu.addItem(item)
        }

        NSLog("[scope] 分享：%@（自己 1 項 + 系統 %d 個服務）",
              tab.url.absoluteString, shareServices.count)
        return menu
    }

    func presentShareMenu() {
        guard let menu = makeShareMenu() else {
            // 走到這裡代表是快捷鍵或診斷。
            NSLog("[scope] 分享：這一頁沒有可以分享的網址（%@）",
                  store.activeTab?.url.absoluteString ?? "沒有分頁")
            NSSound.beep()
            return
        }
        lastShareMenu = menu
        menu.popUp(positioning: nil, at: shareMenuAnchor(), in: rootView.omnibox)
        // `popUp` 阻塞到選單關閉。
        lastShareMenu = nil
    }

    /// 網址欄的左下角。
    func shareMenuAnchor() -> NSPoint {
        NSPoint(x: 12, y: rootView.omnibox.bounds.minY - 4)
    }

    @objc func copyShareLink(_ sender: Any?) {
        copyShareLink(to: .general)
    }

    /// 診斷用獨立 pasteboard，不洗掉使用者的剪貼簿。
    @discardableResult
    func copyShareLink(to pasteboard: NSPasteboard) -> Bool {
        guard let url = store.activeTab?.url, SharePayload.canShare(url: url) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(url.absoluteString, forType: .string)
    }

    @objc func performShareService(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              item.tag >= 0, item.tag < shareServices.count,
              let url = store.activeTab?.url else { return }
        lastShareChoice = item.title
        let payload = SharePayload.items(url: url, title: store.activeTab?.title ?? "")
        let items: [Any] = payload.map { item -> Any in
            switch item {
            case .url(let url): return url
            case .text(let text): return text
            }
        }
        NSLog("[scope] 分享：執行「%@」%@", item.title, url.absoluteString)
        shareServices[item.tag].perform(withItems: items)
    }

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
        case #selector(toggleMobileViewport(_:)):
            menuItem.state = store.activeTab?.viewport.isDesktop == false ? .on : .off
            return store.activeTab != nil
        case #selector(stopLoading(_:)):
            return store.activeTab?.isLoading == true
        case #selector(goBack(_:)):
            return state.canGoBack
        case #selector(goForward(_:)):
            return state.canGoForward
        case #selector(exportReport(_:)):
            // 沒有樣本就沒有東西可匯出。
            return observation.latest != nil
        case #selector(sharePage(_:)):
            return SharePayload.canShare(url: store.activeTab?.url)
        case #selector(nextTab(_:)), #selector(previousTab(_:)):
            return state.tabCount > 1
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return store.activeTab?.find.canStep ?? false
        case #selector(selectTab(_:)):
            // ⌘9 的 tag 是 8，語義是「最後一個」。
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

    /// **只列出現在真的做得到的命令**：面板不能像選單那樣灰掉項目。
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

        let panelOpen = rootView.isObservationPanelVisible
        items.append(CommandItem(
            id: "observation-panel",
            title: panelOpen ? "關閉用量面板" : "用量面板",
            subtitle: "每個分頁的 CPU、記憶體、網路",
            keywords: ["用量", "觀察", "cpu", "記憶體", "memory", "network", "panel", "observation"],
            perform: { [weak self] in
                self?.toggleObservationPanel(nil)
            }
        ))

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

    /// 查詢可以當網址時的「前往 …」。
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

    /// 診斷用：等於按下 ⌘W。
    func debugCloseActiveTab() {
        guard let id = store.activeID else { return }
        store.close(id)
    }

    func debugActivate(index: Int) {
        store.activate(at: index)
    }

    /// 診斷用：關掉**非** active 的分頁不會觸發焦點轉移，是另一條路徑。
    func debugCloseTab(index: Int) {
        guard store.tabs.indices.contains(index) else { return }
        store.close(store.tabs[index].id)
    }

    var debugActiveCEFSurface: CEFSurface? {
        store.activeTab?.surface as? CEFSurface
    }

    /// 診斷用：直接按索引取，避免「先取 active surface 再 activate」的時序錯誤。
    func debugSurface(at index: Int) -> CEFSurface? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].surface as? CEFSurface
    }

    var debugCEFSurfaces: [CEFSurface] {
        store.tabs.compactMap { $0.surface as? CEFSurface }
    }

    // MARK: - 會話診斷

    var debugSessionPath: String { session.path }
    var debugSessionSchemaVersion: Int? { session.schemaVersionOnDisk }
    var debugSessionSaveCount: Int { session.saveCount }
    var debugSessionLastError: String? { session.lastError }
    func debugSessionSnapshot() -> SessionSnapshot {
        store.sessionSnapshot(cleanExit: false) { [scrolls] tab in
            tab.hibernated?.scrollY ?? scrolls.value(for: tab.id)
        }
    }
    func debugFlushSession(cleanExit: Bool) { session.flush(cleanExit: cleanExit) }
    var debugHibernatedCount: Int {
        store.dormantCount
    }
    var debugRealSurfaceCount: Int {
        store.tabs.filter { $0.surface is CEFSurface }.count
    }
    func debugOpenTabs(urls: [URL]) {
        for url in urls { openNewTab(url: url) }
    }

    /// 診斷用：seed 要由沒有分頁的已知狀態開始。
    func debugCloseAllTabs() {
        for index in stride(from: store.count - 1, through: 0, by: -1) {
            debugCloseTab(index: index)
        }
    }

    func debugShowPalette() {
        palette.show(relativeTo: window)
    }

    var debugPaletteItems: [(id: String, title: String, subtitle: String?)] {
        palette.debugItems
    }

    var debugPaletteVisible: Bool { palette.isVisible }

    /// 診斷用：輸入查詢但不執行。
    func debugPaletteType(_ query: String) {
        palette.show(relativeTo: window)
        palette.debugSetQuery(query)
    }

    /// 診斷用：與按 Enter 走同一條路徑。
    func debugPaletteRunFirst() {
        palette.debugRunFirst()
    }

    func debugHidePalette() {
        palette.hide()
    }

    func debugLoad(_ url: URL) {
        store.activeTab?.surface.load(url)
    }

    var debugNavigationState: (canGoBack: Bool, canGoForward: Bool, url: String?) {
        let surface = store.activeTab?.surface
        return (surface?.canGoBack ?? false,
                surface?.canGoForward ?? false,
                surface?.currentURL?.absoluteString)
    }

    func openNewTab() {
        openNewTab(url: Self.blankURL)
    }

    /// 直接載入，不經 `about:blank`，免得啟動里程碑被誤標。
    func openNewTab(url: URL) {
        let tab = store.newTab(url: url)
        tab.surface.load(url)
    }

    // MARK: - 系統開啟網址

    /// 接手系統送來的網址，包括視窗出現之前積壓的那一批。
    private func attachOpenURLs() {
        let queued = OpenURLRouter.shared.attach { [weak self] urls in
            self?.open(urls: urls)
        }
        guard !queued.isEmpty else { return }
        NSLog("[scope] 冷啟動：視窗出現之前已收到 %d 個網址", queued.count)
        open(urls: queued)
    }

    /// 換掉空白分頁、開新分頁還是忽略，由 `OpenURLPolicy` 決定。
    func open(urls: [URL]) {
        let tabs = store.tabs.map { OpenURLTabState(url: $0.url, isActive: $0.id == store.activeID) }
        for decision in OpenURLPolicy.decide(urls: urls, tabs: tabs) {
            switch decision {
            case .ignore(let url):
                NSLog("[scope] 不處理這個網址（scheme 不在白名單）：%@", url.absoluteString)
            case .reuseOnlyTab(let url):
                guard let tab = store.tabs.first else { continue }
                NSLog("[scope] 唯一的空白分頁換成：%@", url.absoluteString)
                store.setURL(url, for: tab.id)
                tab.surface.load(url)
            case .newTab(let url, let foreground):
                NSLog("[scope] 開新分頁（%@）：%@",
                      foreground ? "前景" : "背景", url.absoluteString)
                let tab = store.newTab(url: url, select: foreground)
                tab.surface.load(url)
            }
        }
    }

    // MARK: - 分頁拖出成新視窗

    /// 診斷用：最近一次拖出的判定結果。
    private(set) var lastDragOutDecision: String?

    /// 診斷用：自動化沒有辦法按住滑鼠鍵，所以要能覆寫。
    var debugDragCancelledOverride: Bool?

    private var isDragCancelled: Bool {
        debugDragCancelledOverride ?? (NSEvent.pressedMouseButtons != 0)
    }

    /// 新視窗重新載入同一個網址，然後關掉原分頁：CEF 的 browser 不能換視窗，歷史會失去。
    /// AppKit 不分辨「按 ESC」與「放手」，用滑鼠鍵是否仍然按著判斷（啟發式）。
    private func moveTabToNewWindow(_ id: UUID, at screenPoint: NSPoint) {
        guard let tab = store.tabs.first(where: { $0.id == id }) else { return }

        let decision = TabDragOut.decide(
            screenPoint: screenPoint,
            windowFrames: WindowManager.shared.windowFrames,
            url: tab.url,
            dropAccepted: false,
            cancelled: isDragCancelled
        )

        switch decision {
        case .ignore(let reason):
            lastDragOutDecision = reason
            NSLog("[scope] 拖出分頁：不開新視窗（%@）", reason)
        case .newWindow(let url):
            lastDragOutDecision = "新視窗"
            NSLog("[scope] 拖出分頁：新視窗 %@", url.absoluteString)
            WindowManager.shared.openInNewWindow(url: url, near: screenPoint)
            store.close(id)
            if store.count == 0 {
                // 最後一個分頁被拖走就關視窗。controller 由 `WindowManager` 持有，reopen 時會再開一個分頁。
                window?.performClose(nil)
            }
        }
    }

    /// 把關掉了的視窗叫回來；沒有分頁時補一個。
    func ensureVisible() {
        if store.count == 0 {
            openNewTab()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// `SCOPE_SESSION_PATH` 只給診斷用，避免覆寫使用者的會話。
    private static func sessionPath() -> String {
        ProcessInfo.processInfo.environment["SCOPE_SESSION_PATH"]
            ?? SessionStore.defaultURL().path
    }

    /// 診斷用 `SCOPE_SESSION_OFF=1` 完全關掉會話（`0` 當成開著），避免恢復上一節診斷的分頁。
    private static var sessionEnabled: Bool {
        guard let value = ProcessInfo.processInfo.environment["SCOPE_SESSION_OFF"] else {
            return true
        }
        return value == "0"
    }

    // MARK: - 會話恢復

    /// 讀不到或沒有分頁就開一個新分頁；否則全部建回來，**只有 active 那一個真的載入**。
    private func restoreSession() {
        guard let snapshot = session.load() else {
            NSLog("[scope] 沒有可讀的會話（第一次啟動或檔案損壞），開一個新分頁")
            openNewTab()
            return
        }
        let plan = SessionRestore.plan(for: snapshot)
        guard !plan.isEmpty else {
            NSLog("[scope] 會話是空的，開一個新分頁")
            openNewTab()
            return
        }

        NSLog("[scope] 恢復會話：%d 個分頁（clean_exit=%@）",
              plan.count, snapshot.cleanExit ? "1" : "0")
        restoreTabs(plan)
    }

    /// primary（`session.db`）與 secondary（`windows.json`）共用。
    func restoreTabs(_ plan: [SessionRestore.PlanEntry]) {
        store.restore(plan) { entry in
            // 只有 active 用真引擎；其餘沒有 renderer、沒有網絡請求。
            guard entry.isHibernated else { return self.surfaceFactory.make() }
            // 0 傳成 `nil`（不知道），兩者語義不同。
            return HibernatedSurface(state: HibernatedState(
                url: entry.url,
                title: entry.title,
                scrollY: entry.scrollY > 0 ? entry.scrollY : nil,
                snapshotName: nil,
                hibernatedAt: Date(),
                reason: "會話恢復"
            ))
        }

        if let active = store.activeTab, !(active.surface is any DormantSurface) {
            // 位置要在**載入完成之後**才套用，之前 `scrollTo` 會夾在 0。
            if let entry = plan.first(where: { $0.isActive }), entry.scrollY > 0 {
                pendingRestoreScroll[active.id] = entry.scrollY
                // 套用之前**目標**優先於頁面回報，否則載入途中回報的 0 會被自動寫入。
                scrolls.beginRestore(entry.scrollY, for: active.id)
                NSLog("[scope] 會話恢復：待捲回 %.0f（載入完成之後）", entry.scrollY)
            }
            active.surface.load(active.url)
        }
    }

    /// 喚醒被切到的休眠分頁。引擎排到**下一輪 runloop** 才建，這一輪 snapshot 仍在畫面上，不會閃白。
    /// 用 `DormantSurface` 判斷：沒有引擎的 surface 有兩種（有圖／沒有圖）。
    private func hydrateActiveTabIfNeeded() {
        guard let tab = store.activeTab, tab.surface is any DormantSurface else { return }
        // 已經有還原在飛；`storeDidChange` 在還原期間會被叫很多次。
        guard pendingWakes[tab.id] == nil else { return }

        var trace = WakeTrace(tabID: tab.id, startedAt: Date())
        trace.record(.snapshotShown, at: Date(), note: Self.dormantKind(of: tab.surface))
        pendingWakes[tab.id] = PendingWake(trace: trace,
                                           surface: nil,
                                           scrollTarget: tab.hibernated?.scrollY,
                                           timeout: nil)

        // 目標位置優先於頁面回報，直到 `finishWake`（見 `ScrollRegistry.restoreTargets`）。
        if let target = tab.hibernated?.scrollY, target > 0 {
            scrolls.beginRestore(target, for: tab.id)
        }

        // **先釘住 snapshot**，否則換 surface 之後 `container.sync` 會把它拆掉而閃白。
        container.setOverlay(tab.surface.view, for: tab.id)

        DispatchQueue.main.async { [weak self] in
            self?.beginWake(of: tab.id)
        }
    }

    static func dormantKind(of surface: any ContentSurface) -> String {
        if surface is SnapshotSurface { return "snapshot" }
        return "card"
    }

    // MARK: - 還原

    private func beginWake(of id: UUID) {
        guard var wake = pendingWakes[id] else { return }
        // 使用者已經切走：**不要為看不見的分頁建引擎**。
        guard store.activeID == id,
              let tab = store.tabs.first(where: { $0.id == id }),
              tab.surface is any DormantSurface else {
            finishWake(id, outcome: .abandoned("不再是前景或者已經不是休眠"))
            return
        }

        let url = tab.url
        let engine = surfaceFactory.make()
        guard store.wake(id: id, makeSurface: { _ in engine }) else {
            finishWake(id, outcome: .abandoned("store 拒絕喚醒"))
            return
        }
        // 要在載入之前套用，第一個請求才有對的 UA。
        if let emulation = tab.viewport.emulation {
            engine.setViewportEmulation(emulation)
        }
        wake.surface = engine
        wake.trace.record(.engineCreated, at: Date())
        pendingWakes[id] = wake

        // 引擎的 view 要**真的掛進視窗**才會有第一幀（snapshot 蓋在它上面）。
        storeDidChange()

        wake.trace.record(.loadStarted, at: Date())
        pendingWakes[id] = wake
        engine.load(url)

        // 5 秒放手，不會永遠停在「還原中」。
        let work = DispatchWorkItem { [weak self] in
            self?.finishWake(id, outcome: .abandoned("5 秒內沒有載入完成"))
        }
        wake.timeout = work
        pendingWakes[id] = wake
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// 先裝監聽器（要搶在使用者動作之前），再處理捲動位置與喚醒。
    private func pageDidFinishLoading(_ id: UUID) {
        recordHistory(for: id, titleOnly: false)
        installFormWatch(for: id)
        installScrollWatch(for: id)

        // 目標**不**在這裡移除：重試期間頁面可能還在回報 0，要等套用完成才放手。
        if let target = pendingRestoreScroll[id] {
            guard target > 0,
                  let surface = store.tabs.first(where: { $0.id == id })?.surface else {
                pendingRestoreScroll[id] = nil
                scrolls.endRestore(for: id)
                return
            }
            // 同一個分頁會來**兩次**；捲兩次可能蓋掉使用者剛剛自己捲的位置。
            guard !restoreScrollInFlight.contains(id) else { return }
            restoreScrollInFlight.insert(id)
            applyScroll(target: target, on: surface, for: id) { [weak self] actual in
                NSLog("[scope] 會話恢復：捲回 %.0f，讀回 %@",
                      target,
                      actual.map { String(format: "%.0f", $0) } ?? "讀不到")
                self?.restoreScrollInFlight.remove(id)
                self?.pendingRestoreScroll[id] = nil
                self?.scrolls.endRestore(for: id)
            }
            return
        }

        wakeDidFinishLoading(id)
    }

    private func noteScrollReport(_ surface: any ContentSurface, raw: String) {
        guard let tab = store.tabs.first(where: { $0.surface === surface }) else { return }
        scrolls.noteReport(raw, for: tab.id)
        // 只有位置變了也要寫下去；⌘Q 時引擎已關，問不到位置。`noteChange` 有節流。
        session.noteChange()
    }

    /// 重試的理由與 `installFormWatch` 相同；JS 那邊有守衛，重複安裝是安全的。
    private func installScrollWatch(for id: UUID, attempt: Int = 0) {
        guard attempt < 3,
              let tab = store.tabs.first(where: { $0.id == id }),
              let engine = tab.surface as? CEFSurface,
              engine.isBrowserCreated else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.05 : 0.4)) { [weak self] in
            guard let self,
                  let tab = self.store.tabs.first(where: { $0.id == id }),
                  let engine = tab.surface as? CEFSurface,
                  engine.isBrowserCreated else { return }
            engine.evaluateJavaScript(ScrollCapture.watchExpression, timeout: 1.0) { [weak self] raw in
                // 有回覆就代表裝好了。
                guard raw == nil else { return }
                self?.installScrollWatch(for: id, attempt: attempt + 1)
            }
        }
    }

    /// 要搶在使用者打字之前裝：靠 `input` 事件分辨人打的字與腳本寫入的值。
    /// 載入完成的同一個回呼裡送 `ExecuteJavaScript` 會被引擎丟掉，所以延後再重試；
    /// 仍然失敗時守衛是 `.unknown`（不休眠），方向安全。
    private func installFormWatch(for id: UUID, attempt: Int = 0) {
        guard attempt < 3,
              let tab = store.tabs.first(where: { $0.id == id }),
              let engine = tab.surface as? CEFSurface,
              engine.isBrowserCreated else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.05 : 0.4)) { [weak self] in
            guard let self,
                  let tab = self.store.tabs.first(where: { $0.id == id }),
                  let engine = tab.surface as? CEFSurface,
                  engine.isBrowserCreated else { return }
            engine.evaluateJavaScript(GuardScripts.formExpression, timeout: 1.0) { [weak self] raw in
                // 有回覆就代表裝好了。
                guard raw == nil else { return }
                self?.installFormWatch(for: id, attempt: attempt + 1)
            }
        }
    }

    private func wakeDidFinishLoading(_ id: UUID) {
        guard var wake = pendingWakes[id], wake.trace.time(.loadFinished) == nil else { return }
        wake.trace.record(.loadFinished, at: Date())
        pendingWakes[id] = wake
        applyScrollThenShow(id)
    }

    /// 先捲到休眠時的位置，讀回確認，然後才收起 snapshot。對不上也照樣放手。
    private func applyScrollThenShow(_ id: UUID) {
        guard let wake = pendingWakes[id], let surface = wake.surface else {
            return finishWake(id, outcome: .shown)
        }
        guard let target = wake.scrollTarget, target > 0 else {
            // 不知道原本在哪，或者本來就在頂部。
            return finishWake(id, outcome: .shown)
        }
        applyScroll(target: target, on: surface, for: id) { [weak self] actual in
            guard let self else { return }
            if !ScrollCapture.isRestored(target: target, actual: actual) {
                NSLog("[scope] 還原：捲動對不上（目標 %.0f、讀回 %@）",
                      target,
                      actual.map { String(format: "%.0f", $0) } ?? "讀不到")
            }
            self.noteScrollAndShow(id, target: target, actual: actual)
        }
    }

    /// `scrollTo` → 讀回 → 不對就重試，最多 5 次（載入完成後第一個 `ExecuteJavaScript` 可能被丟掉）。
    /// 交回**讀到的值**：頁面比目標短時 `scrollTo` 會靜靜地夾住。
    private func applyScroll(target: Double,
                             on surface: any ContentSurface,
                             for id: UUID,
                             attempt: Int = 0,
                             completion: @escaping @MainActor (Double?) -> Void) {
        guard attempt < 5 else { return completion(nil) }
        surface.evaluateJavaScript(ScrollCapture.script(toY: target), timeout: 0.4) { _ in
            surface.evaluateJavaScript(ScrollCapture.readExpression, timeout: 0.4) { raw in
                let actual = ScrollCapture.parse(raw)
                if let actual, ScrollCapture.isRestored(target: target, actual: actual) {
                    // 自己記下這個位置：`scroll` 監聽器此時可能未裝好，頁面不會回報，自動寫入就會寫成 0。
                    self.scrolls.noteReport(String(format: "%.2f", actual), for: id)
                    return completion(actual)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.applyScroll(target: target, on: surface, for: id,
                                      attempt: attempt + 1, completion: completion)
                }
            }
        }
    }

    private func noteScrollAndShow(_ id: UUID, target: Double, actual: Double?) {
        if var wake = pendingWakes[id] {
            wake.trace.noteScroll(target: target, actual: actual)
            // 只代表讀到了答案；對不對由 `scrollRestored` 判。
            if actual != nil { wake.trace.record(.scrollApplied, at: Date()) }
            pendingWakes[id] = wake
        }
        finishWake(id, outcome: .shown)
    }

    /// 收起 snapshot 並記一份時序。**只會發生一次**，逾時之後遲到的載入完成不會改寫紀錄。
    private func finishWake(_ id: UUID, outcome: WakeOutcome) {
        guard var wake = pendingWakes.removeValue(forKey: id) else { return }
        wake.timeout?.cancel()
        wake.timeout = nil
        // 之後以頁面回報為準，否則會一直寫過時的位置。
        scrolls.endRestore(for: id)

        switch outcome {
        case .shown:
            wakeShownCount += 1
            wake.trace.record(.engineShown, at: Date())
        case .abandoned(let why):
            wakeAbandonedCount += 1
            lastWakeAbandonReason = why
            wake.trace.record(.abandoned, at: Date(), note: why)
        }

        container.setOverlay(nil, for: id)
        // 背景分頁等它被切到時由 `show` 處理。
        if store.activeID == id { storeDidChange() }

        wakeTraces.append(wake.trace)
        wakeTraceTotal += 1
        if wakeTraces.count > 40 { wakeTraces.removeFirst(wakeTraces.count - 40) }

        let ms = wake.trace.millisecondsToInteractive.map { String(format: "%.0f", $0) } ?? "—"
        let scroll = wake.trace.scrollActual.map { String(format: "%.0f", $0) } ?? "—"
        NSLog("[scope] 還原：%@（可互動 %@ms、次序 %@、捲動讀回 %@）",
              String(id.uuidString.prefix(8)), ms,
              wake.trace.eventNames.joined(separator: ">"), scroll)
    }

    // MARK: - 休眠的前置：活動時間與離開前台的畫面

    /// 分頁離開前台的那一刻截圖。**一定要在 `container.show(tab:)` 之前呼叫**。
    /// 截圖截的是視窗，隱藏的分頁會截到**別的分頁**，所以不截；截不到就保留舊的一張。
    private func captureLeavingTabIfNeeded() {
        guard let leaving = lastActiveID, leaving != store.activeID else { return }
        guard let tab = store.tabs.first(where: { $0.id == leaving }),
              let surface = tab.surface as? CEFSurface,
              surface.isBrowserCreated else { return }

        // **排在截圖的守衛之前**：視窗被遮住時截不到圖，但位置仍然讀得到。
        captureLeavingScroll(for: leaving, surface: surface)

        guard let window, window.isVisible,
              let content = surface.debugContentResponderView,
              content.window === window,
              !content.isHidden, !surface.view.isHidden,
              content.bounds.width > 1, content.bounds.height > 1
        else { return }

        guard let image = SnapshotCapture.capture(window: window, content: content) else {
            NSLog("[scope] 快照：離開 %@ 時截不到圖（保留舊的一張）",
                  String(leaving.uuidString.prefix(8)))
            return
        }
        frames.store(image, for: leaving)
    }

    /// 與截圖同一個瞬間的捲動位置。非同步、可能逾時；讀不到記 nil（不是 0）。
    private func captureLeavingScroll(for id: UUID, surface: CEFSurface) {
        let generation = scrolls.beginCapture(for: id)
        surface.evaluateJavaScript(ScrollCapture.readExpression) { [weak self] raw in
            self?.scrolls.completeCapture(raw, generation: generation, for: id)
        }
    }

    /// **只有切換分頁才更新**，否則一直改標題的分頁永遠不會休眠。
    private func noteActivity() {
        let now = Date()
        for tab in store.tabs where activity[tab.id] == nil {
            // 新分頁也要等滿門檻才休眠。
            activity[tab.id] = TabActivity(at: now)
        }
        guard let activeID = store.activeID, activeID != lastActiveID else { return }
        // 離開的那一個：到現在為止都還在前台。
        if let leaving = lastActiveID { activity[leaving]?.noteForeground(at: now) }
        if activity[activeID] == nil {
            activity[activeID] = TabActivity(at: now)
        } else {
            activity[activeID]?.noteForeground(at: now)
        }
    }


    /// **同步**寫入：非同步的工作會在進程結束時被殺掉。
    func prepareForTermination() {
        session.flush(cleanExit: true)
    }

    // MARK: - 自我重啟與多視窗恢復

    /// 會話關掉時是 nil：不讀也不寫。
    static var windowSessionStore: WindowSessionStore? {
        guard sessionEnabled else { return nil }
        return WindowSessionStore(url: WindowSessionStore.sibling(of: URL(fileURLWithPath: sessionPath())))
    }

    /// 手機視口要記進入之前的桌面 frame（見 `beginMobileFrame`）。
    var restorableFrame: NSRect? { savedDesktopFrame ?? window?.frame }

    func sessionSnapshot() -> SessionSnapshot {
        store.sessionSnapshot(cleanExit: true) { [scrolls] tab in
            tab.hibernated?.scrollY ?? scrolls.value(for: tab.id)
        }
    }

    var hasOpenJSDialog: Bool {
        store.tabs.contains { ($0.surface as? CEFSurface)?.hasOpenJSDialog == true }
    }

    var hasActiveDownload: Bool {
        store.downloads.items.contains { !$0.phase.isTerminal }
    }

    struct DebugTabInfo {
        let id: UUID
        let index: Int
        let title: String
        let url: String
        let isLoading: Bool
        let isActive: Bool
        /// 未建立時 0。
        let browserIdentifier: Int
        /// 面板用它分辨「休眠中」與「量不到」。
        let isDormant: Bool
        /// `isLoading`，或者已叫了 `load()` 但第一個載入事件還沒到。休眠守衛讀的是這一個。
        let isBusyLoading: Bool
    }

    var debugTabs: [DebugTabInfo] {
        store.tabs.enumerated().map { index, tab in
            DebugTabInfo(id: tab.id,
                         index: index,
                         title: tab.title,
                         url: tab.url.absoluteString,
                         isLoading: tab.isLoading,
                         isActive: tab.id == store.activeID,
                         browserIdentifier: (tab.surface as? CEFSurface)?.browserIdentifier ?? 0,
                         isDormant: tab.surface is any DormantSurface,
                         isBusyLoading: tab.isLoading
                            || ((tab.surface as? CEFSurface)?.hasPendingLoad ?? false))
        }
    }

    // MARK: - 診斷：用量面板

    var debugObservationVisible: Bool { rootView.isObservationPanelVisible }

    var debugPanelAppearance: String { rootView.observationPanel.debugAppearance }
    var debugObservationFeed: ObservationFeed { observation }

    func debugToggleObservationPanel() { toggleObservationPanel(nil) }
    func debugSetObservationPanel(_ visible: Bool) { setObservationPanelVisible(visible) }

    var debugPanelWidth: CGFloat { rootView.observationPanel.frame.width }
    var debugContentWidth: CGFloat { rootView.contentContainer.frame.width }
    var debugWindowContentWidth: CGFloat { window?.contentView?.bounds.width ?? 0 }
    /// 面板推窄內容區之後，它必須跟著變窄。
    var debugSurfaceViewWidth: CGFloat? { store.activeTab?.surface.view.frame.width }
    var debugFirstResponder: NSResponder? { window?.firstResponder }

    var debugPanelSortMode: PanelSortMode { rootView.observationStore.sortMode }
    func debugPanelSetSort(_ mode: PanelSortMode) { rootView.observationStore.sortMode = mode }

    /// 直接回畫面用的 `PanelRow`，不另造一份。
    var debugPanelRows: [PanelRow] { rootView.observationStore.visibleRows }

    var debugPanelLevel: String {
        switch rootView.observationStore.navigator.level {
        case .overview: return "overview"
        case .origins: return "origins"
        case .origin: return "origin"
        }
    }

    var debugPanelInteractionCount: Int {
        rootView.observationStore.navigator.interactionCount
    }

    var debugPanelUpdateMilliseconds: Double {
        rootView.observationStore.lastUpdateMilliseconds
    }

    var debugPanelSettledMilliseconds: Double {
        rootView.observationStore.lastSettledMilliseconds
    }

    func debugSettledSamples(panelVisible: Bool) -> [Double] {
        costLog.filter { $0.panelVisible == panelVisible }.map(\.milliseconds)
    }

    var debugPanelFocusedOrigin: String? {
        rootView.observationStore.navigator.focusedOrigin
    }

    /// 與畫面的 `onTapGesture` 走同一個方法。
    @discardableResult
    func debugPanelTapRow(_ index: Int) -> Bool {
        let rows = rootView.observationStore.visibleRows
        guard rows.indices.contains(index) else { return false }
        rootView.observationStore.openOrigins(tabID: rows[index].id)
        return true
    }

    @discardableResult
    func debugPanelTapOrigin(_ index: Int) -> Bool {
        guard let row = rootView.observationStore.focusedRow,
              row.origins.indices.contains(index) else { return false }
        rootView.observationStore.openOrigin(row.origins[index].origin, tabID: row.id)
        return true
    }

    @discardableResult
    func debugPanelTapRow(id: UUID) -> Bool {
        let rows = rootView.observationStore.visibleRows
        guard rows.contains(where: { $0.id == id }) else { return false }
        rootView.observationStore.openOrigins(tabID: id)
        return true
    }

    func debugPanelBack() { rootView.observationStore.back() }

    /// nil = 不在清單裡。
    var debugPanelFocusedOriginDetail: (origin: String, bytes: UInt64, requests: Int,
                                        thirdParty: Bool, share: Double?)? {
        guard let origin = rootView.observationStore.focusedOrigin,
              let row = rootView.observationStore.focusedRow else { return nil }
        return (origin.origin, origin.bytes, origin.requestCount,
                origin.isThirdParty, row.share(ofOrigin: origin.bytes))
    }

    var debugPanelTotals: (bytes: UInt64, requests: Int, dropped: Int,
                           gaps: Int, consistent: Bool)? {
        guard let model = rootView.observationStore.model, let totals = model.totals else {
            return nil
        }
        return (totals.bytes, totals.requests, totals.droppedEvents,
                totals.sequenceGaps, model.isConsistent)
    }

    /// 與定時 tick 走同一條路徑。
    func debugRefreshObservation() { observation.refreshNow() }
}

// MARK: - 休眠

extension BrowserWindowController: HibernationWorker {

    /// 先用同步守衛篩走，其餘才問引擎（非同步）。
    /// 問一個正在載入的分頁只會得到 `.unknown`，會蓋掉 `loading` 這個真正的原因。
    func hibernationCandidates(now: Date) async -> [HibernationCandidate] {
        struct Row {
            let tab: TabModel
            let isActive: Bool
            let idleFor: TimeInterval
            let isLoading: Bool
            let hasActiveDownload: Bool
            let findBarOpenWithQuery: Bool
            let needsProbe: Bool
        }

        let threshold = hibernation.settings.threshold
        var rows: [Row] = []

        for tab in store.tabs {
            // 已經休眠，沒有 renderer 可以省。
            guard !(tab.surface is any DormantSurface) else { continue }
            // **從來沒有在前台顯示過的分頁可能還沒有 browser**，沒有東西可以省。
            guard let engine = tab.surface as? CEFSurface, engine.isBrowserCreated else {
                continue
            }
            // 還原中的分頁不可以休眠：snapshot 正蓋在引擎上面。
            guard pendingWakes[tab.id] == nil else { continue }
            // Agent 正在駕駛的分頁不可以休眠，否則 Agent 讀不到頁面。
            guard !tab.control.isAgentControlled else { continue }

            let isActive = tab.id == store.activeID
            // 沒有活動記錄當 0 秒（不夠久），方向安全。
            let idleFor = activity[tab.id]?.idleDuration(now: now) ?? 0
            let hasActiveDownload = store.downloads.items.contains {
                $0.tabID == tab.id && !$0.phase.isTerminal
            }
            let findBarOpenWithQuery = tab.find.isOpen && !tab.find.query.isEmpty

            // 前台、不夠久、或已有同步守衛攔住的，不必問 JS。
            // `isLoading` 要加上 `hasPendingLoad`：renderer 起動期間還沒有載入事件，會被當成閒置空白頁。
            let isLoading = tab.isLoading || engine.hasPendingLoad
            let blocked = isActive || idleFor < max(0, threshold)
                || isLoading || hasActiveDownload || findBarOpenWithQuery

            rows.append(Row(tab: tab, isActive: isActive, idleFor: idleFor,
                            isLoading: isLoading,
                            hasActiveDownload: hasActiveDownload,
                            findBarOpenWithQuery: findBarOpenWithQuery,
                            needsProbe: !blocked))
        }

        let answers = await probeGuards(for: rows.filter(\.needsProbe).map {
            GuardProbeTarget(id: $0.tab.id, surface: $0.tab.surface)
        })

        return rows.map { row in
            // 沒有探測的分頁已經被攔住，`.unknown` 不會改變結果。
            let engineAnswers = answers[row.tab.id]
            let guards = GuardAnswers.local(isLoading: row.isLoading,
                                            hasActiveDownload: row.hasActiveDownload,
                                            findBarOpenWithQuery: row.findBarOpenWithQuery,
                                            engine: hibernationUsesEngineAnswers ? engineAnswers : nil,
                                            unanswered: hibernationUnansweredVerdict)
            return HibernationCandidate(id: row.tab.id,
                                        isActive: row.isActive,
                                        idleFor: row.idleFor,
                                        guards: guards)
        }
    }

    /// **永遠會回**：`GuardProbeBatch` 有整體逾時。
    private func probeGuards(for targets: [GuardProbeTarget]) async -> [UUID: EngineGuardAnswers] {
        guard !targets.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            let batch = GuardProbeBatch(targets: targets) { answers in
                continuation.resume(returning: answers)
            }
            // 這一行之前不可以有 `await`：`batch` 只活在這個 closure 裡。
            batch.start()
        }
    }

    /// 取圖 → 背景寫檔 → 換 surface 並關舊引擎 → 等 `OnBeforeClose`。
    /// 取圖或寫檔失敗、關閉逾時都照樣休眠；只有沒有分頁、沒有引擎或 store 拒絕才算失敗。
    func hibernate(_ id: UUID,
                   reason: String,
                   completion: @escaping @MainActor (HibernationResult) -> Void) {
        waitForFrameThenHibernate(id, reason: reason, completion: completion, attempt: 0)
    }

    /// 等離開前台那張圖編碼完，最多 200ms；等不到就照樣休眠，不卡住佇列。
    private func waitForFrameThenHibernate(_ id: UUID,
                                           reason: String,
                                           completion: @escaping @MainActor (HibernationResult) -> Void,
                                           attempt: Int) {
        if frames.peek(for: id) == nil, frames.isEncoding(id), attempt < 4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.waitForFrameThenHibernate(id, reason: reason,
                                                completion: completion, attempt: attempt + 1)
            }
            return
        }
        performHibernate(id, reason: reason, completion: completion)
    }

    private func performHibernate(_ id: UUID,
                                  reason: String,
                                  completion: @escaping @MainActor (HibernationResult) -> Void) {
        guard let tab = store.tabs.first(where: { $0.id == id }) else {
            completion(HibernationResult(id: id, snapshotName: nil, closeAcknowledged: false,
                                         closeSeconds: 0, problem: "分頁已經不在了"))
            return
        }
        guard let engine = tab.surface as? CEFSurface, engine.isBrowserCreated else {
            completion(HibernationResult(id: id, snapshotName: nil, closeAcknowledged: false,
                                         closeSeconds: 0, problem: "沒有可關的引擎"))
            return
        }

        let started = Date()

        // 前台分頁不應該走到這裡。不 assert（避免 crash），但要留下證據。
        if store.activeID == id {
            activeHibernationCount += 1
            NSLog("[scope] 休眠：**前台**分頁 %@ 被休眠（政策第一條應該攔住）",
                  String(id.uuidString.prefix(8)))
        }
        // 取走而不是複製，免得圖一直佔住記憶體。
        let frame = frames.take(for: id)
        // nil = 不知道，與 0 是兩件事。
        let scrollY = scrolls.take(for: id)
        let name = frame.map { _ in SnapshotStore.name(tabID: id, now: started) }
        let base = HibernatedState(url: tab.url, title: tab.title, scrollY: scrollY,
                                   snapshotName: nil, hibernatedAt: started, reason: reason)

        writeSnapshot(frame, name: name) { [weak self] written in
            guard let self else { return }
            let state = base.withSnapshot(written)
            let surface: any ContentSurface
            if let written {
                surface = SnapshotSurface(state: state, imageProvider: { [weak self] in
                    self?.snapshots.read(named: written)
                })
            } else {
                // 沒有圖就用文字卡片。
                surface = HibernatedSurface(state: state)
            }

            let closeStarted = Date()
            guard self.store.hibernate(id: id, state: state, surface: surface) else {
                completion(HibernationResult(id: id, snapshotName: written,
                                             closeAcknowledged: false, closeSeconds: 0,
                                             problem: "store 拒絕（前景分頁或者已經休眠）"))
                return
            }
            self.waitForClose(engine, timeout: self.hibernation.settings.closeTimeout) { acknowledged in
                completion(HibernationResult(id: id,
                                             snapshotName: written,
                                             closeAcknowledged: acknowledged,
                                             closeSeconds: Date().timeIntervalSince(closeStarted),
                                             problem: nil))
            }
        }
    }

    /// **在背景佇列做**：同步 I/O 會令主執行緒停頓。
    private func writeSnapshot(_ frame: FrameCache.Frame?,
                               name: String?,
                               completion: @escaping @MainActor (String?) -> Void) {
        guard let frame, let name else { return completion(nil) }

        // GCD 的 block 是 `@Sendable`，要用盒子帶 main-actor 的回呼過去。
        final class Box: @unchecked Sendable {
            let data: Data
            let directory: URL
            let name: String
            let maxFiles: Int
            let maxAge: TimeInterval
            let maxTotalBytes: Int
            let completion: @MainActor (String?) -> Void
            init(data: Data, directory: URL, name: String,
                 maxFiles: Int, maxAge: TimeInterval, maxTotalBytes: Int,
                 completion: @escaping @MainActor (String?) -> Void) {
                self.data = data
                self.directory = directory
                self.name = name
                self.maxFiles = maxFiles
                self.maxAge = maxAge
                self.maxTotalBytes = maxTotalBytes
                self.completion = completion
            }
        }
        let box = Box(data: frame.data, directory: snapshots.directory, name: name,
                      maxFiles: snapshots.maxFiles, maxAge: snapshots.maxAge,
                      maxTotalBytes: snapshots.maxTotalBytes,
                      completion: completion)
        DispatchQueue.global(qos: .utility).async {
            let ok = SnapshotStore.writeEncoded(box.data, directory: box.directory, name: box.name)
            if ok {
                // `writeEncoded` 不會清理，要自己叫，否則 crash 留下的孤兒檔會一直累積。
                SnapshotStore.prune(directory: box.directory, maxFiles: box.maxFiles,
                                    maxAge: box.maxAge, maxTotalBytes: box.maxTotalBytes)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if ok {
                        box.completion(box.name)
                    } else {
                        NSLog("[scope] 快照：寫入失敗，這個分頁用文字卡片（%@）",
                              box.name)
                        box.completion(nil)
                    }
                }
            }
        }
    }

    /// **一定要輪詢，不可以等固定時間**：有 OOPIF 時可以由幾十毫秒到十幾秒。
    /// 逾時回 `false`，呼叫者照樣當休眠成功。
    private func waitForClose(_ surface: CEFSurface,
                              timeout: TimeInterval,
                              completion: @escaping @MainActor (Bool) -> Void) {
        if surface.debugDidClose {
            return completion(true)
        }
        final class Box: @unchecked Sendable {
            let surface: CEFSurface
            let deadline: Date
            let completion: @MainActor (Bool) -> Void
            var timer: Timer?
            init(surface: CEFSurface, timeout: TimeInterval,
                 completion: @escaping @MainActor (Bool) -> Void) {
                self.surface = surface
                self.deadline = Date().addingTimeInterval(timeout)
                self.completion = completion
            }
        }
        let box = Box(surface: surface, timeout: timeout, completion: completion)
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if box.surface.debugDidClose {
                    box.timer?.invalidate()
                    box.timer = nil
                    box.completion(true)
                } else if Date() > box.deadline {
                    box.timer?.invalidate()
                    box.timer = nil
                    box.completion(false)
                }
            }
        }
        // `.common`：選單開著（tracking mode）時，預設 mode 的 timer 不會 fire。
        RunLoop.main.add(timer, forMode: .common)
        box.timer = timer
    }
}

// MARK: - 休眠診斷介面

extension BrowserWindowController {

    var debugDormantCount: Int { store.dormantCount }

    struct DebugHibernationTab {
        let id: UUID
        let title: String
        let url: String
        let isActive: Bool
        let surfaceKind: String
        let state: HibernatedState?
        /// 離開前台時的畫面快取大小（只對未休眠的分頁有意義）。
        let frameBytes: Int
        let rendererPIDs: [Int32]
        let keepReason: KeepReason?
    }

    var debugHibernationTabs: [DebugHibernationTab] {
        store.tabs.map { tab in
            let kind: String
            switch tab.surface {
            case is SnapshotSurface: kind = "snapshot"
            case is any DormantSurface: kind = "card"
            case is CEFSurface: kind = "cef"
            default: kind = "other"
            }
            let browserID = (tab.surface as? CEFSurface)?.browserIdentifier ?? 0
            return DebugHibernationTab(
                id: tab.id,
                title: tab.title,
                url: tab.url.absoluteString,
                isActive: tab.id == store.activeID,
                surfaceKind: kind,
                state: tab.hibernated,
                frameBytes: frames.peek(for: tab.id)?.data.count ?? 0,
                rendererPIDs: browserID == 0 ? [] : (Observation.rendererPIDsByBrowser[browserID] ?? []),
                keepReason: hibernation.lastKeeps[tab.id]
            )
        }
    }

    /// 休眠分頁的舊 view 應該已經拆掉，不計在內。
    var debugInstalledViewCount: Int { container.installedCount }
    /// 包含 `installed`／`overlays` 都不再引用的孤兒。
    var debugContainerSubviewCount: Int { container.subviewCount }

    var debugHibernationStats: (scans: Int, hibernated: Int, failed: Int,
                               unresponsive: Int, maxConcurrent: Int,
                               candidates: Int, busy: Bool) {
        (hibernation.scanCount, hibernation.hibernateCount, hibernation.failedCount,
         hibernation.unresponsiveCount, hibernation.maxConcurrent,
         hibernation.lastCandidateCount, hibernation.isHibernating)
    }

    /// **只可以在 `SCOPE_HIB_TEST` 之下呼叫**：把答不出來的守衛當作安全，令休眠動作走得完。
    func debugAssumeUnansweredGuardsSafe() {
        hibernationUnansweredVerdict = .safe
        // 連引擎的答案一起關掉：這裡驗的是休眠動作，不是守衛。
        hibernationUsesEngineAnswers = false
        NSLog("[scope] 診斷：未實作的守衛當作安全（C5 之前的臨時設定，產品不會這樣跑）")
    }

    func debugScanHibernation() { hibernation.scanNow() }

    /// 診斷用：模擬離開前台時截不到圖，驗「沒有圖照樣休眠」。
    func debugDropFrame(for id: UUID) { frames.discard(for: id) }

    func debugHibernationFramePixel(for id: UUID) -> (r: Int, g: Int, b: Int)? {
        guard let frame = frames.peek(for: id) else { return nil }
        return FrameCache.centerPixel(of: frame.data)
    }

    /// 診斷用：從來沒有在前台出現過的分頁。
    func debugOpenTabInBackground(url: URL) {
        let tab = store.newTab(url: url, select: false)
        tab.surface.load(url)
    }

    /// 診斷用：走真的 `DownloadCenter.begin`，與真下載一樣。
    @discardableResult
    func debugBeginFakeDownload(tabID: UUID, id: UInt32 = 999) -> UInt32 {
        store.downloads.ensureDirectory()
        _ = store.downloads.begin(id: id, tabID: tabID, suggestedName: "hib-probe.bin")
        return id
    }

    func debugEndFakeDownload(id: UInt32) {
        guard let item = store.downloads.item(id: id) else { return }
        store.downloads.update(id: id, receivedBytes: item.receivedBytes,
                               totalBytes: item.totalBytes, speed: -1, phase: .cancelled)
    }

    /// 診斷用：不經掃描，直接問。
    func debugGuardState(for id: UUID) -> GuardState? {
        guard let tab = store.tabs.first(where: { $0.id == id }) else { return nil }
        let hasActiveDownload = store.downloads.items.contains {
            $0.tabID == tab.id && !$0.phase.isTerminal
        }
        return GuardAnswers.local(isLoading: tab.isLoading,
                                  hasActiveDownload: hasActiveDownload,
                                  findBarOpenWithQuery: tab.find.isOpen && !tab.find.query.isEmpty,
                                  unanswered: hibernationUnansweredVerdict)
    }
}

extension BrowserWindowController {
    var debugHibernationLastResult: HibernationResult? { hibernation.lastResult }
}

extension BrowserWindowController {
    /// 診斷用：四個引擎守衛當未知，不會休眠任何分頁。
    func debugUseStrictGuards() {
        hibernationUnansweredVerdict = .unknown
        hibernationUsesEngineAnswers = false
    }

    func debugUseEngineGuards() {
        hibernationUsesEngineAnswers = true
    }
}

// MARK: - 還原診斷介面

extension BrowserWindowController {

    var debugWakeTraces: [WakeTrace] { wakeTraces }
    var debugLastWakeTrace: WakeTrace? { wakeTraces.last }
    var debugWakeTraceTotal: Int { wakeTraceTotal }
    var debugPendingWakeCount: Int { pendingWakes.count }

    var debugWakeOutcomes: (shown: Int, abandoned: Int, lastReason: String?) {
        (wakeShownCount, wakeAbandonedCount, lastWakeAbandonReason)
    }

    var debugActiveHibernationCount: Int { activeHibernationCount }

    /// `scrollY` 的 `nil`（不知道）與 0 不同。
    var debugHibernatedStates: [(id: UUID, url: String, title: String,
                                 snapshot: String?, scrollY: Double?)] {
        store.tabs.compactMap { tab in
            guard let state = tab.hibernated else { return nil }
            return (id: tab.id, url: state.url.absoluteString, title: state.title,
                    snapshot: state.snapshotName, scrollY: state.scrollY)
        }
    }

    var debugSnapshotDirectory: URL { snapshots.directory }

    /// 診斷用：正在進行、未終結的還原時序。
    func debugPendingWakeTrace(_ id: UUID) -> WakeTrace? { pendingWakes[id]?.trace }
    var debugPendingWakeIDs: [UUID] { Array(pendingWakes.keys) }
    var debugOverlayCount: Int { container.overlayCount }

    var debugOverlayIDs: [UUID] { container.overlayIDs }

    func debugReadScrollY(at index: Int, completion: @escaping @MainActor (Double?) -> Void) {
        guard store.tabs.indices.contains(index) else { return completion(nil) }
        store.tabs[index].surface.evaluateJavaScript(ScrollCapture.readExpression) { raw in
            completion(ScrollCapture.parse(raw))
        }
    }

    func debugScroll(toY y: Double, at index: Int, completion: @escaping @MainActor () -> Void) {
        guard store.tabs.indices.contains(index) else { return completion() }
        store.tabs[index].surface.evaluateJavaScript(ScrollCapture.script(toY: y)) { _ in
            completion()
        }
    }

    /// 診斷用：走產品的 `applyScroll`（含重試）。`debugScroll` 只送一次，可能被引擎丟掉而停在 0。
    func debugApplyScroll(toY y: Double, at index: Int,
                          completion: @escaping @MainActor (Double?) -> Void) {
        guard store.tabs.indices.contains(index) else { return completion(nil) }
        applyScroll(target: y, on: store.tabs[index].surface,
                    for: store.tabs[index].id, completion: completion)
    }

    /// `nil` = 不知道。
    func debugHibernatedScrollY(at index: Int) -> Double? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].hibernated?.scrollY
    }

    func debugCanGoBack(at index: Int) -> Bool? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].surface.canGoBack
    }

    /// 診斷用：截整個視窗，因為還原中那一層沒有 CEF 內容區可以裁。
    func debugWindowCentrePixel() -> (r: Int, g: Int, b: Int)? {
        guard let window, window.windowNumber > 0,
              let full = SnapshotCapture.windowImage(windowNumber: window.windowNumber)
        else { return nil }
        let rect = CGRect(x: full.width / 2, y: full.height / 2, width: 1, height: 1)
        guard let centre = full.cropping(to: rect),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1,
                                      bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(centre, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return ok ? (Int(bytes[0]), Int(bytes[1]), Int(bytes[2])) : nil
    }

    /// 診斷用：引擎 view 已掛著，但使用者見到的仍然是 overlay。
    func debugIsEngineBehindOverlay(_ id: UUID) -> Bool {
        guard let tab = store.tabs.first(where: { $0.id == id }) else { return false }
        guard tab.surface is CEFSurface else { return false }
        return container.overlayView(for: id) != nil
    }
}

// MARK: - 守衛診斷介面

extension BrowserWindowController {

    /// 診斷用：用 `debugProbe` 取回**原始**字串；`evaluateJavaScript` 會把錯誤變成 nil，與逾時分不開。
    func debugEvaluate(at index: Int, expression: String,
                       completion: @escaping @MainActor (String?) -> Void) {
        guard store.tabs.indices.contains(index),
              let surface = store.tabs[index].surface as? CEFSurface else {
            return completion(nil)
        }
        surface.debugProbe(expression) { raw in
            completion(raw)
        }
    }

    func debugFocusContent(at index: Int) {
        debugSurface(at: index)?.focusContent()
    }

    /// 診斷用：當成**真的按鍵**送出，假造的 `input` 事件驗不到表單守衛。
    /// 要經 `NSApp.postEvent`，`NSApp.currentEvent` 才會是它。
    func debugSendText(_ text: String, at index: Int) {
        guard let window, store.tabs.indices.contains(index) else { return }
        debugFocusContent(at: index)
        for character in text {
            let string = String(character)
            guard let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: string,
                charactersIgnoringModifiers: string,
                isARepeat: false,
                keyCode: 0
            ) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// 診斷用：等於使用者按第一個按鈕。
    func debugDismissJSDialog(at index: Int) {
        debugSurface(at: index)?.debugDismissJSDialog()
    }

    func debugJSDialog(at index: Int) -> (open: Bool, count: Int) {
        guard let surface = debugSurface(at: index) else { return (false, 0) }
        return (surface.hasOpenJSDialog, surface.jsDialogCount)
    }

    /// 診斷用：**即時探測一次**，不經掃描（掃描會跳過已被同步守衛攔住的分頁）。
    func debugProbeEngineGuards(at index: Int,
                                completion: @escaping @MainActor (EngineGuardAnswers) -> Void) {
        guard store.tabs.indices.contains(index),
              let surface = store.tabs[index].surface as? CEFSurface,
              surface.isBrowserCreated else { return completion(.unavailable) }
        let batch = GuardProbeBatch(targets: [GuardProbeTarget(id: store.tabs[index].id,
                                                               surface: surface)]) { answers in
            completion(answers.values.first ?? .unavailable)
        }
        batch.start()
    }

    var debugGuardProbeOverruns: Int { GuardProbeBatch.overruns }
}
