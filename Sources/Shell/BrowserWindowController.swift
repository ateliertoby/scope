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

    /// 這一個視窗是不是「會話的主人」。
    ///
    /// 只有 primary 讀寫 `session.db`。secondary 是 C6 拖出來的新視窗：
    /// 它**完全不碰會話資料庫** —— 理由見 `WindowManager` 的檔頭
    /// （schema 沒有視窗這一維，兩個視窗都寫就互相覆蓋）。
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

    /// 會話持久化。**在恢復完成之後**才開始追蹤變更（見 `restoreSession`）。
    private let session: SessionCoordinator

    /// 休眠分頁的畫面快照（M3）。目前只有「分頁關閉時刪檔」這一條路徑 ——
    /// 真正寫入是 C3 的 coordinator。
    let snapshots: SnapshotStore

    /// 每個分頁「離開前台那一刻」的畫面（M3 C3）。
    ///
    /// 為甚麼不是休眠那一刻才截：休眠的對象一定是背景分頁，而截圖截的是
    /// 視窗 —— 那時視窗上是**另一個**分頁。見 `FrameCache` 的檔頭。
    private let frames = FrameCache()

    /// 每個分頁「現在的捲動位置」（M3 C6）。
    ///
    /// 兩個來源：頁面自己的節流回報（⌘Q 那一刻用得上，因為那時引擎已經
    /// 關了）與離開前台時的強制讀取（要與截圖同一個瞬間）。
    private let scrolls: ScrollRegistry

    /// 會話恢復的 active 分頁：載入完成之後要捲回上次的位置。
    ///
    /// 與 `pendingWakes` 分開的理由：那一個是「從休眠醒來」，有時序、有
    /// overlay 要收；這一個只是「剛載入完捲一下」。混在一起會令
    /// `WakeTrace` 出現一個沒有 snapshot 的 `snapshotShown`。
    private var pendingRestoreScroll: [UUID: Double] = [:]
    /// 已經把 `scrollTo` 送出去、正在等讀回的會話恢復。擋的是同一個分頁的
    /// `pageDidFinishLoading` 來兩次（`load(url)` 之後 `about:blank` 的完成
    /// 先到，實測）。
    private var restoreScrollInFlight: Set<UUID> = []

    /// 每個分頁的活動時間（M3 C1 的 `TabActivity`）。時間來源只有 `Date()`，
    /// 而查詢時由呼叫者傳 `now` —— 這一段沒有任何時鐘狀態。
    private var activity: [UUID: TabActivity] = [:]

    /// 上一次的 active 分頁。用來認出「剛剛離開前台的那一個」——
    /// 截圖要趁它還掛在畫面上。
    private var lastActiveID: UUID?

    /// 正在還原（喚醒）的分頁（M3 C4）。
    ///
    /// **可以同時有多個**：快速連按 ⌘1 ⌘2 會令兩個分頁先後開始載入。
    /// 這裡不做「取消第一個」—— 它已經建立了 renderer，取消只是把它留在
    /// 背景，而下一次休眠會收拾它。
    private var pendingWakes: [UUID: PendingWake] = [:]

    /// 最近 40 次還原的時序。診斷與回歸讀它（`SCOPE_HIB_TEST=wake`）。
    private(set) var wakeTraces: [WakeTrace] = []
    /// **累計**完成過幾次還原。`wakeTraces` 有 40 條上限，所以它的 count
    /// 會飽和 —— 診斷要問「這一次有沒有新的」，一定要用這個單調遞增的數字。
    private(set) var wakeTraceTotal = 0

    /// 還原的**結果**，成功與放手分開算（C8 的 soak 要報「還原放手 0 次」）。
    ///
    /// 為甚麼不直接用 `wakeTraceTotal`：那是「完成」的次數，兩種結果都算。
    /// 一個「三次還原全部放手」的 soak 與「三次全部成功」在它眼中一模一樣，
    /// 而前者正是「休眠吃掉了使用者的東西」那個最壞情況。
    private(set) var wakeShownCount = 0
    private(set) var wakeAbandonedCount = 0
    private(set) var lastWakeAbandonReason: String?

    /// 前台分頁被休眠幾次。
    ///
    /// 政策第一條是「在前台永不休眠」，所以產品裡這一格**永遠是 0**。它存在
    /// 的理由正是不相信那一條：soak 要一個獨立於政策的計數，如果哪天
    /// `isActive` 判斷錯了（例如切換中的一瞬間），這一格會動。同一個事實也
    /// 由 soak 每 15 秒取樣一次「前台是不是引擎」交叉驗證。
    private(set) var activeHibernationCount = 0

    private struct PendingWake {
        var trace: WakeTrace
        var surface: (any ContentSurface)?
        /// 休眠時記下的捲動位置。nil = 不知道（不是 0）。
        var scrollTarget: Double?
        var timeout: DispatchWorkItem?
    }

    private enum WakeOutcome {
        case shown
        case abandoned(String)
    }

    /// 休眠排程（M3 C3）。**只有 primary 會啟動**：secondary 不讀寫會話，
    /// 生命週期也不同（M3 §2「不做」）。
    private(set) lazy var hibernation = HibernationCoordinator(worker: self)

    /// 當引擎**答不出來**（或者診斷叫它閉嘴）時，四個引擎守衛用甚麼答案。
    ///
    /// 產品永遠是 `.unknown`，而 `.unknown` 等於「不休眠」—— 這是白名單。
    var hibernationUnansweredVerdict: GuardVerdict = .unknown

    /// 掃描時要不要採用引擎答的那四個守衛（C5）。
    ///
    /// 產品永遠是 `true`。C3／C4 的診斷會把它關掉，理由與「未實作」那時
    /// 完全一樣：那些腳本要量的是**休眠機制**（快照、renderer、停頓、佇列），
    /// 而它們用的是「完全乾淨」的頁面 —— C5 之後那些頁面會被真的守衛
    /// 判定為安全，於是在門檻 0 秒的診斷設定下，分頁在量完之前就睡著了。
    /// C3 第一版就是這樣紅的：三個分頁開完之後，兩個已經變成 snapshot。
    ///
    /// 關掉之後行為與 C3 那時一模一樣（四個守衛＝`hibernationUnansweredVerdict`），
    /// 所以那些腳本繼續量同一件事。守衛本身由 `SCOPE_HIB_TEST=guards2` 驗。
    var hibernationUsesEngineAnswers = true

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

    /// 已經見過的 download id。只用來判斷「有新下載」而自動開面板 ——
    /// 若照「有沒有進行中的下載」去開，使用者關掉面板之後每一次進度更新
    /// 都會把它彈回來，變成關不掉的視窗。
    private var seenDownloadIDs: Set<UInt32> = []

    /// 上一次在分享面板選了哪一個服務（`nil` = 取消或還沒選過）。
    private(set) var lastShareChoice: String?

    /// 診斷用：SCOPE_SOAK_MINUTES / SCOPE_MEM_TEST —— C5：長時間 soak 與記憶體。
    /// 觀察層的資料來源。**唯一擁有者**：面板與診斷共用同一個排空，
    /// 否則兩邊會互相搶事件（排空是消費性的，搶輸那邊永遠顯示 0）。
    private(set) lazy var observation = ObservationFeed()

    /// M4 M2：Agent bridge 的唯讀語境（console 收集、分頁快照、截圖）。
    /// 邏輯全在 `AgentContextProvider.swift`，這裡只有建立與接線。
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

    /// 進入手機視口之前的視窗 frame。`nil` = 視窗現在不是被手機視口縮過的。
    private var savedDesktopFrame: NSRect?
    /// ⌥⌘M 由桌面切過去時用哪一個機型（上一次用過的）。
    private var lastMobileProfile: ViewportProfile = .preset(.iphone)

    /// FSD 分頁「連按兩下才接管」的狀態。測試會換上自己的時鐘。
    var fsdTakeoverGate = FSDTakeoverGate()
    /// 時限到了把按鈕由橙色變回紫色。
    private var fsdDisarmWork: DispatchWorkItem?

    private var tabStrip: TabStripView { rootView.tabStrip }
    private var container: ContentContainerView { rootView.contentContainer }

    init(mode: WindowMode = .primary) {
        let factory = SurfaceFactory()
        let store = TabStore(makeSurface: { factory.make() })
        let scrolls = ScrollRegistry()
        let session = SessionCoordinator(path: Self.sessionPath(),
                                         enabled: mode == .primary && Self.sessionEnabled) { [store, scrolls] in
            // 休眠中的分頁位置住在 `HibernatedState`（`scrolls` 那時已經被
            // `take` 走了），有引擎的才問 registry。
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
        // 只有主視窗記住位置。secondary 若也記，第二個視窗會疊在主視窗上，
        // 而使用者會以為「拖出來的新視窗開了但裡面是空白」。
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
        // 選單動作走 responder chain，所以確保它一定在鏈上。
        window.makeFirstResponder(rootView)
        wire()
        if mode == .primary {
            restoreSession()
            // 冷啟動帶網址時，Apple Event 可能在視窗存在之前就到了（排在 router）。
            // 在這裡才接手，是因為上面的 `restoreSession()` 已經決定好「有沒有一個
            // 未動過的空白分頁可以換掉」。
            attachOpenURLs()
        }
        // 恢復之後才開始追蹤：之前每一次 `restore` 的變更通知都會排一次寫入，
        // 而那個時候的清單還是恢復到一半的。
        session.startTracking()
        // 令「啟動之後甚麼都沒做就 crash」也留下一個會話。
        // 一次寫入幾毫秒，換來「第一次開的分頁不會因為未滿五秒就消失」。
        session.noteChange()
        startObservation()
        if mode == .primary {
            hibernation.start()
        }

        // 視窗重新成為 key（由別的 app 切回來、命令面板關閉之後）要把焦點
        // 交還給頁面，否則打字會落在一個看不見的地方。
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
        // 每一個新建立的引擎都要接上「頁面回報的捲動位置」。接在這裡而不是
        // 三個建立點各自接：漏一個的症狀是「那些分頁 ⌘Q 之後回到頂部」，
        // 而它完全看不出來（其他分頁是對的）。
        surfaceFactory.decorate = { [weak self] surface in
            (surface as? CEFSurface)?.scrollReportHandler = { [weak self] surface, raw in
                self?.noteScrollReport(surface, raw: raw)
            }
            (surface as? CEFSurface)?.consoleMessageHandler = { [weak self] surface, level, message, source, line in
                self?.agentContext.noteConsole(surface, level: level, message: message,
                                               source: source, line: line)
            }
            // M7 M1：背景 CDP 事件（console stack、network）。
            surface.onDevToolsEvent = { [weak self, weak surface] method, params in
                guard let self, let surface else { return }
                self.agentContext.noteDevToolsEvent(surface, method: method, params: params)
            }
            // M4 M3：批註 overlay 的回程（邏輯全在 PinCoordinator.swift）。
            (surface as? CEFSurface)?.pinEventHandler = { surface, payload in
                PinCoordinator.shared.handlePinEvent(from: surface, payload: payload)
            }
        }

        store.onChange = { [weak self] in
            self?.storeDidChange()
        }
        // 分頁關閉 → 刪掉它的休眠快照。六個 `store.close(id)` 呼叫點
        // 各自清理的話，總有一天漏一個，而症狀只是「目錄慢慢變大」。
        store.onTabClosed = { [weak self] id in
            self?.snapshots.deleteAll(for: id)
            self?.frames.discard(for: id)
            self?.scrolls.discard(for: id)
            self?.agentContext.tabClosed(id)
            self?.activity[id] = nil
            self?.pendingRestoreScroll[id] = nil
            // 還原到一半被關掉：那一層 overlay 與 trace 一起收掉。
            self?.finishWake(id, outcome: .abandoned("分頁在還原途中被關閉"))
        }

        // 還原要等「主 frame 真的載入完」才套用捲動位置、收起 snapshot。
        // 這個時機只有 store 收得到（它是 surface 的 delegate）。
        store.onLoadFinished = { [weak self] id in
            self?.pageDidFinishLoading(id)
        }
        store.onLoadFailed = { [weak self] id in
            self?.finishWake(id, outcome: .abandoned("載入失敗"))
        }
        // M4 M1：歷史記錄（只記 http/https，判斷在 SessionCoordinator）。
        store.onTitleUpdated = { [weak self] id in
            self?.recordHistory(for: id, titleOnly: true)
        }
        // M4 M2：上一頁的 console 錯誤／失敗請求不屬於新的一頁。
        store.onLoadStarted = { [weak self] id in
            self?.agentContext.navigationStarted(id)
        }
        // M7 M1：目前分頁的錯誤數變了 → 只更新工具列徽章。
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
        // C6：由別的 app 拖一條網址／一個檔案到分頁列 → 開分頁。
        //
        // 走的是與「系統開啟網址」同一條政策（`open(urls:)`）：唯一的空白分頁
        // 會被換掉、重複網址只開一個。兩條路各寫一份的話，「拖進來」與
        // 「open -a」對同一個網址會有不同結果，而使用者只會覺得隨機。
        tabStrip.onOpenDroppedURLs = { [weak self] urls in
            self?.open(urls: urls)
        }
        // C6：分頁被拖出視窗之後放手。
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
        // M5 M1：Handover／Takeover 切換鈕。
        rootView.toolbar.onToggleAutopilot = { [weak self] in
            self?.controlButtonClicked()
        }

        // M6 M1：手機視口。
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

        // 逐 tab 的搜尋結果。**只在還是 active tab 時更新 UI**：背景分頁的
        // 結果會經由 store 存進該 tab 的 `find`，但畫面上那個 bar 顯示的是
        // 目前分頁，拿背景數字去更新它就是「切了 tab 但數字是別人的」。
        store.onFindChange = { [weak self] id in
            guard let self, id == self.store.activeID else { return }
            self.refreshFindBar()
            self.activateFirstMatchIfNeeded()
        }

        // 下載。三個回呼都是「使用者按了」→ 交給 store 做決定；
        // 這一層只負責開 Finder／開關面板。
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

    // MARK: - 觀測層

    /// 把觀察層接起來。
    ///
    /// **取樣常駐**：SPEC §6.2 說「L1 永遠開啟」，指的是取樣，不是面板佔著畫面。
    /// 所以 feed 在 app 啟動就開始跑（1Hz，約 0.7% 一個核心），面板只是顯示。
    /// 半年後若有人想把這裡改成「開面板才取樣」，請先讀 C5 的量測：沒有 baseline
    /// 的話，打開面板的頭 5 秒會全部顯示 `—`，而 `—` 看起來像壞了。
    private func startObservation() {
        // `SCOPE_OBS_OFF=1`：整個觀測層不啟動（不取樣、不排空、不聚合）。
        //
        // **它存在的唯一理由是 A/B 量測**（C5）：要證明「觀測層沒有拖慢瀏覽」，
        // 就必須有一個真的關掉它的對照組。沒有這個開關，我只能比較「有觀測層的
        // 今天」與「沒有觀測層的 M1 基線」—— 而那兩者相隔幾天、CEF 版本與網站
        // 都不同，量到的差異不能歸給觀測層。
        //
        // 關掉之後：面板永遠空白、匯出會拒絕（沒有樣本）。這是刻意的 ——
        // 一個「看起來有數字但其實沒量」的對照組，比沒有對照組更危險。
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

    /// 一份新快照 → 面板。順便量「建模型 + 推給 SwiftUI + 排版」的時間。
    ///
    /// 為什麼要在這裡量而不是只量 `PanelModel.build`：H4 的預算是「UI 更新 < 8ms」，
    /// 而建模型通常只佔其中一小部分。只量前半段，就會得出一個看起來很漂亮、
    /// 但與使用者感受無關的數字。
    private func applyObservation(_ snapshot: ObservationFeed.Snapshot) {
        let started = DispatchTime.now().uptimeNanoseconds
        let store = rootView.observationStore
        store.apply(snapshot)
        if rootView.isObservationPanelVisible {
            rootView.observationPanel.layoutSubtreeIfNeeded()
        }
        let dataElapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        store.noteUpdateDuration(dataElapsed)

        // 第二個數字：由 tick 開始，到主執行緒再次空閒。
        //
        // 為什麼需要它：SwiftUI 的 body 求值與繪製會被合併到之後的 run loop，
        // 不在上面的同步區段之內。第一版只量同步區段，得出 0.04ms ——
        // 一個漂亮但假的數字（差一點就寫進報告）。
        //
        // **但這個邊界包含的不只是面板**：CEF 的訊息泵、其他 timer 都在同一條
        // 主執行緒上。所以它只可以與「面板關著」的同一個量度相比（差值），
        // 不可以當成「面板用了 13ms」。診斷就是這樣用的（見 `panelUpdateCost`）。
        let visible = rootView.isObservationPanelVisible
        DispatchQueue.main.async { [weak store, weak self] in
            guard let store, let self else { return }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            store.noteSettledDuration(elapsed)
            self.costLog.append((milliseconds: elapsed, panelVisible: visible))
            if self.costLog.count > 300 { self.costLog.removeFirst(self.costLog.count - 300) }
        }
    }

    /// 「由 tick 開始到主執行緒空閒」的耗時歷史，連同當時面板是否開著。
    /// 診斷用兩組相減，得出「面板引起的額外時間」。
    private(set) var costLog: [(milliseconds: Double, panelVisible: Bool)] = []

    func setObservationPanelVisible(_ visible: Bool) {
        guard visible != rootView.isObservationPanelVisible else { return }
        rootView.setObservationPanelVisible(visible)
        refreshToolbar()
        if visible {
            // 由開啟面板那一刻起算「第 1 次互動」（見 `PanelNavigator`）。
            rootView.observationStore.panelOpened()
            // 立刻量一次：不用等最多 1 秒的下一個 tick 才有數字。
            observation.refreshNow()
        } else {
            // 收起之後把鍵盤交回頁面。面板本身不接受 first responder，
            // 但關掉一個「剛剛點過」的區域之後，焦點沒有去處是很常見的。
            focusActiveContent()
        }
    }

    private func storeDidChange() {
        // **次序是規格，不是風格**：
        //
        // 1. 趁舊分頁仍然在畫面上截圖（`container.show` 之後就截到新的一頁）；
        // 2. 才決定要不要把新的 active 由休眠喚醒（換 surface）；
        // 3. 最後才重畫容器。
        //
        // 把 1 放到 2 之後，使用者切走再切回來會見到**上一個分頁**的快照 ——
        // 一張看起來完全正常的錯圖，而所有「有冇圖」的斷言都會 PASS。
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
        // 切換或關掉分頁時收起網址欄編輯狀態，免得舊分頁的網址殘留在輸入框裡。
        if store.activeID != lastActiveID, rootView.omnibox.isPresenting {
            if window?.firstResponder === rootView.omnibox.field.currentEditor() {
                window?.makeFirstResponder(nil)
            }
            rootView.omnibox.dismiss()
        }
        // 切走了、關掉了、已經不是 FSD：按過的第一下作廢。
        if store.activeID != lastActiveID || store.activeTab?.control != .fsd {
            disarmFSDTakeover()
        }
        refreshToolbar()

        // 焦點只跟著「分頁切換」，不跟著每一次狀態更新（見 focusedTabID 的註解）。
        if store.activeID != focusedTabID {
            // find bar 是逐 tab 的：切過去要顯示那一頁自己的狀態，
            // 不是把上一頁的 `3/17` 留在畫面上。
            syncFindBarForActiveTab()
            focusActiveContent()
        }

        // 最後才記「有東西變了」：這一步只會排一個五秒後的寫入，
        // 但放在前面就會連「hydrate 失敗」這種沒有內容變化的路徑也寫一次。
        session.noteChange()
        lastActiveID = store.activeID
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
        // find bar 同理 —— 而且它比網址欄更容易撞到：切 tab（⌘1）之後
        // `storeDidChange` 會走到這裡，若搶了焦點，使用者接下來打的字
        // 會全部掉進頁面。
        guard !rootView.findBar.isEditing else { return }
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
        rootView.omnibox.present(text: displayURLForActiveTab())
    }

    /// 網址欄平時顯示的字。about:blank 對使用者沒有意義（它其實是內建新分頁頁面），留空。
    private func displayURLForActiveTab() -> String {
        guard let url = store.activeTab?.surface.currentURL,
              url.absoluteString != "about:blank" else { return "" }
        return url.absoluteString
    }

    /// 工具列跟著分頁／載入／網址／面板／批註模式的狀態走（冪等，可以多叫）。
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

    // MARK: - 手機視口（M6 M1）

    /// ⌥⌘M：目前分頁在桌面與（上一次用過的）手機視口之間切換。
    @objc func toggleMobileViewport(_ sender: Any?) {
        guard let tab = store.activeTab else { return NSSound.beep() }
        applyViewport(tab.viewport.isDesktop ? lastMobileProfile : .desktop, to: tab)
    }

    /// 把視口套用到一個分頁。只有前景分頁才動視窗。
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

    /// 停靠（M6 M2）之前：視窗的 frame 由停靠決定，這裡只更新「回到桌面時還原甚麼」。
    /// 一定要在 `setFrame` 之前叫（手機視口要記住停靠前的 frame）。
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
        // 手機尺寸不可以寫進 autosave：視口本身不跨啟動保存，
        // 否則在手機視口按 ⌘Q，下次啟動就是一個 393pt 寬的桌面視窗。
        if mode == .primary { window.setFrameAutosaveName("") }
    }

    /// 回傳進入手機視口之前的 frame（沒有就 nil）。
    private func endMobileFrame() -> NSRect? {
        guard let frame = savedDesktopFrame else { return nil }
        savedDesktopFrame = nil
        // 設定 autosave name 可能會套用存檔的 frame，所以呼叫者要在這之後才 setFrame。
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

    /// M5 M1：人類即時 Takeover。由 `ScopeApplication.sendEvent` 呼叫；
    /// 回 `true` = 事件已被吃掉（`Esc`，或 FSD 的誤觸）。判斷全在 `AutopilotTakeover`。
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
        // 用這一下自己的時限（Esc 1.0 秒、按鈕 1.5 秒）：按鈕仍是橙色就代表再按一下仍有效。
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

    /// 冪等；不重畫工具列（呼叫者自己決定）。
    private func disarmFSDTakeover() {
        fsdDisarmWork?.cancel()
        fsdDisarmWork = nil
        fsdTakeoverGate.disarm()
    }

    private func closeTab(id: UUID) {
        store.close(id)
        // 最後一個分頁被關掉：關掉視窗（與 Safari／Chrome 在 macOS 上的行為一致；
        // 點 Dock 圖示會由 AppDelegate.applicationShouldHandleReopen 補回新分頁）。
        // 只在視窗顯示中才關，不影響無頭單元測試。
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

    /// ⌥⇧I：目前分頁的批註模式（指／框）。邏輯在 `PinCoordinator`。
    @objc func togglePinMode(_ sender: Any?) {
        guard let surface = store.activeTab?.surface else { return NSSound.beep() }
        PinCoordinator.shared.togglePinMode(for: surface, in: window)
    }

    /// ⌥⌘I：目前分頁的 DevTools。
    @objc func showDevTools(_ sender: Any?) {
        store.activeTab?.surface.showDevTools()
    }

    private func dismissOmnibox() {
        rootView.omnibox.dismiss()
        focusActiveContent()
    }

    /// 診斷用（`SCOPE_FIND_TEST`）：不必真的按 ⌘F。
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
    /// 診斷用：first responder 與每個分頁內容 view 的身分。
    ///
    /// 只看 class 名不夠 —— 兩個 tab 的內容 view 都是 `RenderWidgetHostViewCocoa`，
    /// 「焦點在頁面上」與「焦點在**另一個**分頁上」在字串上看起來一樣。
    var debugFocusIdentities: String {
        let responder = window?.firstResponder.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let contents = (0..<store.count).map { index -> String in
            let view = (store.tabs[index].surface as? CEFSurface)?.debugContentResponderView
            let id = view.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
            return "\(index):\(id)"
        }
        return "responder=\(responder) contents=\(contents.joined(separator: " "))"
    }

    /// 診斷用：first responder 是誰（只看 class 名，不印整個物件）。
    var debugFocusDescription: String {
        guard let responder = window?.firstResponder else { return "nil" }
        let name = String(describing: type(of: responder))
        let content = debugActiveCEFSurface?.debugContentResponderView
        return name + (responder === content ? "（就是內容 view）" : "（不是內容 view）")
    }

    /// 焦點是不是在頁面內容上（ESC 之後應該是）。
    ///
    /// 用「responder 是內容 view 或者它的子孫」而不是身分相等：
    /// CEF 的 `GetWindowHandle()` 給的是 view 樹的根，真正的
    /// `RenderWidgetHostViewCocoa` 可能是它裡面的一層。要求身分相等會把
    /// 「焦點正確」判成錯，而這個錯誤會令人去改一個沒有壞的地方。
    var debugFocusIsInContent: Bool {
        guard let content = debugActiveCEFSurface?.debugContentResponderView,
              let responder = window?.firstResponder else { return false }
        if responder === content { return true }
        guard let view = responder as? NSView else { return false }
        return view.isDescendant(of: content)
    }

    /// 診斷用：first responder 的 view 祖先鏈（由它自己往上到 window 的 contentView）。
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

    /// 診斷用（`SCOPE_OMNIBOX_TEST`）：不必真的按 ⌘L。
    func debugShowOmnibox() { presentOmnibox() }
    func debugTypeInOmnibox(_ text: String) { rootView.omnibox.field.stringValue = text }
    func debugCommitOmnibox() { commitOmnibox(rootView.omnibox.currentText) }
    var debugOmniboxVisible: Bool { rootView.omnibox.isPresenting }

    var tabCount: Int { store.count }

    /// 診斷用：選單驗證看到的狀態。選單 dump 要靠它才分得清
    /// 「狀態錯了」與「dump 沒有重新驗證」。
    var debugCommandState: BrowserCommandState { state }

    /// 測試用：目前分頁。
    var debugActiveTab: TabModel? { store.activeTab }

    /// 診斷用：目前分頁的內容層。焦點測試要比對 first responder 是否在它裡面。
    var debugActiveSurface: (any ContentSurface)? { store.activeTab?.surface }

    // MARK: - 診斷：視圖（拖放要驗「誰是放置目標」）

    var debugTabStrip: TabStripView { rootView.tabStrip }
    var debugContentContainer: ContentContainerView { rootView.contentContainer }
    var debugRootView: BrowserRootView { rootView }

    /// 這一個視窗是不是會話的主人（＝會不會讀寫 `session.db`）。
    ///
    /// 診斷刻意斷言這個**布林**而不是「資料庫裡有幾行」：診斷檯本身跑在
    /// `SCOPE_SESSION_OFF=1` 之下（否則每一節都會恢復上一節的分頁），
    /// 在那個環境裡「沒有打開資料庫」對所有視窗都成立 —— 一條永遠為真的
    /// 斷言等於沒有斷言。
    var debugIsSessionOwner: Bool { mode == .primary }
    var debugActiveIndex: Int? { store.tabs.firstIndex(where: { $0.id == store.activeID }) }

    // MARK: - 下載（⌥⌘L）

    @objc func toggleDownloadsPanel(_ sender: Any?) {
        rootView.setDownloadsPanelVisible(!rootView.isDownloadsPanelVisible)
    }

    /// 下載清單有任何變動（開始、進度、完成、取消）。
    private func downloadsChanged() {
        let items = store.downloads.items
        rootView.downloadsStore.apply(items)

        let ids = Set(items.map(\.id))
        if !ids.subtracting(seenDownloadIDs).isEmpty {
            rootView.setDownloadsPanelVisible(true)
        }
        seenDownloadIDs = ids
    }

    /// 在 Finder 顯示。已結束但檔案不存在（取消／失敗）就開資料夾 ——
    /// 一個按下去完全沒有反應的按鈕，比一個「開了資料夾但檔案不在」更難理解。
    private func revealDownload(_ item: Download) {
        if FileManager.default.fileExists(atPath: item.destination) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.destination)])
        } else {
            NSWorkspace.shared.open(store.downloads.directory)
        }
    }

    /// 診斷用：不必真的按 ⌥⌘L。
    var debugDownloads: [Download] { store.downloads.items }
    var debugDownloadsDirectory: URL { store.downloads.directory }
    var debugDownloadsPanelVisible: Bool { rootView.isDownloadsPanelVisible }
    func debugToggleDownloadsPanel() { toggleDownloadsPanel(nil) }
    func debugCancelDownload(id: UInt32) { store.cancelDownload(id: id) }

    // MARK: - 頁內搜尋（⌘F）

    /// 顯示 find bar 並搶焦點（⌘F）。
    ///
    /// 與用量面板（⌘⇧E）**相反**：面板不搶焦點（使用者只是要看），
    /// find bar 一定要搶（使用者接下來要打字）。搶錯這一邊，
    /// 症狀是「按了 ⌘F，打了字，字跑到頁面裡」。
    @objc func showFindBar(_ sender: Any?) {
        guard let tab = store.activeTab else { return }
        tab.find.isOpen = true
        rootView.findBar.present(query: tab.find.query)
        if !tab.find.query.isEmpty {
            // 重新開一個搜尋：上一次的高亮可能已經隨導航消失，
            // 而 bar 上顯示的 n/m 必須對應**現在**這一頁。
            tab.find.beginSearch(tab.find.query)
            tab.surface.find(tab.find.query, forward: true, findNext: false)
        }
        refreshFindBar()
    }

    /// 使用者在輸入框打字。
    private func findQueryChanged(_ text: String) {
        guard let tab = store.activeTab else { return }
        tab.find.isOpen = true
        tab.find.beginSearch(text)
        if text.isEmpty {
            // 清空輸入框 = 取消高亮，但**不關 bar**（使用者可能只是想換字）。
            tab.surface.stopFinding()
            refreshFindBar()
            return
        }
        // 新查詢用 `findNext: false`（重啟搜尋，由頁面開頭掃）。
        // Chromium 對「剛開始的搜尋」回報 `activeMatchOrdinal = 0`，
        // 見下面 `activateFirstMatchIfNeeded` 的說明。
        tab.surface.find(text, forward: true, findNext: false)
        refreshFindBar()
    }

    /// 下一個／上一個。`findNext: true` 才是在同一個搜尋裡跳 ——
    /// 傳 false 會重設搜尋，按「下一個」永遠停在第一個。
    private func findStep(forward: Bool) {
        guard let tab = store.activeTab, tab.find.canStep else { return }
        tab.surface.find(tab.find.query, forward: forward, findNext: true)
    }

    /// ESC／× ：關掉 bar 並**清掉高亮**。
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

    /// 剛開始的搜尋要「啟動第一個」才會回報 `1/N`。
    ///
    /// 實測（SCOPE_CEF_TRACE）：`Find(text, findNext: false)` 的回報是
    /// `count=17 ordinal=0` —— 找到 17 個，但沒有任何一個是 active。
    /// 直接顯示就會得到 `–/17`，而使用者第一次按 Enter 才變成 `1/17`
    /// （看起來像「第一次按沒反應」）。所以結果一到、而 ordinal 仍然是 0 時，
    /// 補一次 forward 的 `findNext`：這一步把第一個 match 變成 active，
    /// 之後的 `n/m` 與 Enter 的行為就都對了。
    ///
    /// 只做一次（`pendingActivation` 在 `beginSearch` 時設定）：
    /// 搜尋進行中反覆補刀會令 highlight 不斷由頭跳。
    private func activateFirstMatchIfNeeded() {
        guard let tab = store.activeTab else { return }
        if tab.find.needsActivation {
            tab.find.noteActivationSent()
            tab.surface.find(tab.find.query, forward: true, findNext: true)
            scheduleActivationRetry(for: tab.id)
        }
    }

    /// 補送 `findNext` 之後，如果 ordinal 仍然是 0，再試一次（上限 3 次）。
    ///
    /// 為甚麼需要它：`pendingActivation` 是「只做一次」的旗標，而補送的那一次
    /// 有可能剛好落在 Chromium 仍在收尾第一次搜尋的時間窗內，被吃掉。
    /// 那時畫面上會永遠停在 `–/17`（有 17 個匹配、沒有一個 active），
    /// 按 Enter 才會動 —— 使用者的感覺就是「⌘F 搜尋壞了」。
    /// 2026-11-12 在負載 9 的機器上實測到（等 15 秒都沒有 active match）。
    ///
    /// 用 `DispatchQueue.main.asyncAfter` 而不是 `Timer`：C4 那次實測
    /// `Timer` + `RunLoop.main.add(.common)` 在 CEF 的 message loop 下沒有觸發。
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

    /// 每次補啟動／重試都會遞增；舊的排程看到 token 不同就放棄。
    /// 沒有它，快速改查詢字時上一次的排程會對新的一次搜尋補送 `findNext`。
    private var activationRetryToken = 0

    /// 把 active tab 的狀態畫到 bar 上。
    private func refreshFindBar() {
        guard let tab = store.activeTab else { return }
        rootView.findBar.update(query: tab.find.query, summary: tab.find.summary)
    }

    /// 切 tab 時：顯示那一頁自己的搜尋狀態；那一頁沒開過就收起 bar。
    ///
    /// **不重跑搜尋**：重跑會由第一個 match 開始，把使用者記住的 `3/17`
    /// 變成 `1/17`。保留計數是刻意的，代價是「若 CEF 的高亮沒有跟著
    /// browser 留住，回來會見到數字對但沒有黃色」—— 這一條由 C2 的診斷驗
    /// （`SCOPE_FIND_TEST` 步驟 6）。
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

    /// 匯出用量報告（`⌘⇧S`）。
    @objc func exportReport(_ sender: Any?) {
        presentExportPanel()
    }

    /// 存檔面板 → 寫檔。
    ///
    /// 不做「先寫再問」：報告裡有主機名與用量，寫去哪裡應該由使用者決定。
    /// 也不在成功之後彈視窗 —— 存檔面板本身就是確認，再彈一個 alert 只是
    /// 多一次點擊。
    func presentExportPanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ReportExport.suggestedFilename()
        panel.canCreateDirectories = true
        panel.message = "匯出用量報告（.md 或 .json）"
        panel.prompt = "匯出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportReport(to: url)
    }

    /// 寫一份報告到指定路徑。診斷與腳本都走這一條。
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
        // 只在有人看著畫面的時候彈窗。`SCOPE_EXPORT_REPORT` 是無人的，
        // 彈一個沒人按的視窗會令腳本卡死。
        guard ProcessInfo.processInfo.environment["SCOPE_EXPORT_REPORT"] == nil else { return }
        let alert = NSAlert()
        alert.messageText = "匯出失敗"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
    // MARK: - 分享（C7）

    /// 分享目前的頁面（`⌘⇧K`，或「檔案 → 分享…」）。
    ///
    /// **為甚麼不是 `NSSharingServicePicker`**：計劃寫的是 picker，第一版也照做了，
    /// 但實測它在本機**完全畫不出任何視窗** —— `show(relativeTo:of:preferredEdge:)`
    /// 在 0.06–0.5 秒之後返回，期間全系統視窗清單（CGWindowList，含其他進程）
    /// 一個都沒有增加；同一個進程裡普通的 `NSMenu.popUp` 卻畫得出（layer=101，
    /// 對照組）。同一段程式在一個最小 AppKit 程式、以及有 bundle id 的 .app 裡
    /// 結果一樣，所以不是我們的接線問題，而是這個環境的 picker 不顯示。
    ///
    /// 交一個「按了冇反應」的分享，就是 C1 那個投訴（「點了沒反應」）的翻版。
    /// 所以改成自己彈一個 `NSMenu`：服務清單仍然由系統給
    /// （`NSSharingService.sharingServices(forItems:)`），而選單的顯示
    /// 是**可以證實**的（診斷會用 CGWindowList 數出來）。
    ///
    /// 代價要寫明：`sharingServices` 在 macOS 13 被標為 deprecated
    /// （官方建議改用 `standardShareMenuItem`，但那個 API 未放進選單之前
    /// `submenu` 是 nil，拿不到清單）。deprecated 不等於不能用，實測這部機
    /// 回 7 個服務。若將來它真的消失，這裡會退化成「只有拷貝連結」——
    /// 而不是整個功能消失。
    @objc func sharePage(_ sender: Any?) {
        presentShareMenu()
    }

    /// 最近一次分享的 items（給診斷）。`nil` = 沒有分享過。
    ///
    /// 診斷要斷言的是「items 的形狀」，不是「有沒有 crash」——
    /// 後者在面板完全空白時也照樣綠。
    private(set) var lastShareItems: [ShareItem]?

    /// 最近一次彈出的分享選單（給診斷；也是選單存活期間的持有者）。
    private(set) var lastShareMenu: NSMenu?

    /// 選單上「系統服務」那幾項對應的服務物件（`tag` 是索引）。
    private var shareServices: [NSSharingService] = []

    /// 建立分享選單（**不顯示**）。`nil` = 這一頁沒有東西可以分享。
    ///
    /// 與「顯示」分開，是因為 `popUp` 會阻塞到選單關閉（選單追蹤迴圈），
    /// 而自動化沒有辦法關掉一個沒有人按的選單（ESC 進不去、`cancelTracking`
    /// 由背景執行緒呼叫也無效 —— 兩個都實測過）。所以診斷只能驗「選單裡有甚麼」，
    /// 以及最後用背景執行緒看它有沒有真的畫在螢幕上。
    func makeShareMenu() -> NSMenu? {
        guard let tab = store.activeTab, SharePayload.canShare(url: tab.url) else {
            return nil
        }

        let items = SharePayload.items(url: tab.url, title: tab.title)
        lastShareItems = items

        let menu = NSMenu(title: "分享")
        // 每一項我們都自己指定 target，所以不需要 AppKit 再問一次。
        menu.autoenablesItems = false

        // 第一項是我們自己的：系統的服務清單裡沒有「拷貝連結」，
        // 而它是分享一整頁時最常用的一個（Safari 也有）。
        // 也因為它是我們實作的，所以「真的能用」這一點可以被完全驗證
        // （寫入 pasteboard 再讀回來），不需要靠別的 app 有反應。
        let copy = NSMenuItem(title: "拷貝連結", action: #selector(copyShareLink(_:)), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        menu.addItem(.separator())

        // 系統的服務。清單會隨使用者裝了哪些 app、登入了哪些帳號而變，
        // 所以不寫死（寫死等於永遠落後）。
        //
        // deprecation：這一行是整個專案唯一一個 `sharingServices` 呼叫，而它
        // 在 macOS 13 被標為 deprecated。官方建議的 `standardShareMenuItem`
        // 在未放進選單之前 `submenu` 是 nil（實測：加了、`update()` 之後仍然是
        // nil），拿不到清單。deprecated ≠ 不能用，實測本機回 7 個服務；
        // 若將來它真的消失，這裡會退化成「只有拷貝連結」，而不是整個功能消失。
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

    /// 彈出分享選單（`⌘⇧K`）。
    func presentShareMenu() {
        guard let menu = makeShareMenu() else {
            // 灰掉的那一項按不到；走到這裡代表是快捷鍵或診斷。
            NSLog("[scope] 分享：這一頁沒有可以分享的網址（%@）",
                  store.activeTab?.url.absoluteString ?? "沒有分頁")
            NSSound.beep()
            return
        }
        lastShareMenu = menu
        menu.popUp(positioning: nil, at: shareMenuAnchor(), in: rootView.omnibox)
        // `popUp` 阻塞到選單關閉，所以回來代表已經收起。
        lastShareMenu = nil
    }

    /// 選單的彈出位置：網址欄的左下角（＝「這一頁」在畫面上的位置）。
    ///
    /// 用整個 contentView 當錨點會令選單從視窗正中間彈出來，看起來像別人的東西。
    func shareMenuAnchor() -> NSPoint {
        NSPoint(x: 12, y: rootView.omnibox.bounds.minY - 4)
    }

    /// 拷貝目前分頁的網址。預設寫系統剪貼簿。
    @objc func copyShareLink(_ sender: Any?) {
        copyShareLink(to: .general)
    }

    /// 寫進指定的 pasteboard。診斷用一個獨立 pasteboard，
    /// 免得把使用者正在複製的東西洗掉。
    @discardableResult
    func copyShareLink(to pasteboard: NSPasteboard) -> Bool {
        guard let url = store.activeTab?.url, SharePayload.canShare(url: url) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(url.absoluteString, forType: .string)
    }

    /// 使用者選了一個系統服務。
    @objc func performShareService(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              item.tag >= 0, item.tag < shareServices.count,
              let url = store.activeTab?.url else { return }
        lastShareChoice = item.title
        // 服務收到的 items 與選單建立時一致：只有網址 + （非空）標題。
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
            // 沒有樣本就沒有東西可匯出 —— 讓它灰掉，而不是匯出一份空殼。
            return observation.latest != nil
        case #selector(sharePage(_:)):
            // `about:blank` 沒有網址可以給人。灰掉比「彈一個空的面板」好。
            return SharePayload.canShare(url: store.activeTab?.url)
        case #selector(nextTab(_:)), #selector(previousTab(_:)):
            return state.tabCount > 1
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            // 沒有搜尋字就沒有「下一個」——灰掉，而不是按了不動。
            return store.activeTab?.find.canStep ?? false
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

    // MARK: - 會話診斷（C4）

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
    /// 現在有幾個分頁是休眠的（沒有 renderer）。
    var debugHibernatedCount: Int {
        store.dormantCount
    }
    /// 現在有幾個分頁掛著真引擎。
    var debugRealSurfaceCount: Int {
        store.tabs.filter { $0.surface is CEFSurface }.count
    }
    /// 一次開多個分頁（seed 用）。逐個 `openNewTab` 與使用者按 ⌘T 同一條路。
    func debugOpenTabs(urls: [URL]) {
        for url in urls { openNewTab(url: url) }
    }

    /// 關掉全部分頁（seed 用）。
    ///
    /// 種子要由**已知狀態**開始：啟動時本來就有一個空白分頁（或上一次的會話），
    /// 直接再開 N 個就會得到 N+1 個。第一版就是這樣：`SEED-READY count=6`。
    func debugCloseAllTabs() {
        for index in stride(from: store.count - 1, through: 0, by: -1) {
            debugCloseTab(index: index)
        }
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

    // MARK: - 系統開啟網址（C5）

    /// 視窗接手「系統送來的網址」。回傳積壓在 router 裡、視窗出現之前就收到的
    /// 那一批（冷啟動）。
    private func attachOpenURLs() {
        let queued = OpenURLRouter.shared.attach { [weak self] urls in
            self?.open(urls: urls)
        }
        guard !queued.isEmpty else { return }
        NSLog("[scope] 冷啟動：視窗出現之前已收到 %d 個網址", queued.count)
        open(urls: queued)
    }

    /// 把一批外部網址變成動作（換掉空白分頁／開新分頁／忽略）。
    ///
    /// 判斷全部交給 `OpenURLPolicy`（純函數、有單元測試）；這裡只負責動手。
    /// 分開的理由是「要不要重用空白分頁」出錯的話，症狀很貴：使用者正在看的
    /// 那一頁被覆蓋掉，而且沒有 undo。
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

    // MARK: - 分頁拖出成新視窗（C6）

    /// 最近一次拖出的判定結果（給診斷與 log）。`nil` = 沒有發生過。
    private(set) var lastDragOutDecision: String?

    /// 診斷用：覆寫「拖曳是否被取消」。
    ///
    /// 真正的判斷是 `NSEvent.pressedMouseButtons != 0`，而自動化沒有辦法
    /// 令滑鼠鍵按著不放。沒有這個開關，「按 ESC 不會開新視窗」那條分支就
    /// 永遠沒有測試覆蓋（而它正是最容易寫錯的一條）。
    var debugDragCancelledOverride: Bool?

    private var isDragCancelled: Bool {
        debugDragCancelledOverride ?? (NSEvent.pressedMouseButtons != 0)
    }

    /// 一個分頁被拖離所有視窗之後放手。
    ///
    /// **選項 A**：新視窗載入同一個網址，然後關掉原分頁。歷史會失去 ——
    /// CEF 的 browser 不能換視窗，這是硬限制，不是偷懶（見 `TabDragOut`）。
    ///
    /// `cancelled` 的判斷：`draggingSession(_:endedAt:operation:)` **沒有**
    /// 「取消」旗標，AppKit 把「拖到沒有目標的地方放手」與「按 ESC」
    /// 報成同一件事（空 operation）。兩者都要分辨，否則「拖出去之後按 ESC」
    /// 會開一個新視窗 —— 那是使用者最不希望發生的事。
    /// 用「滑鼠鍵是否仍然按著」分辨：按 ESC 時手指還在拖，放手時已經鬆開。
    /// 這是一個**未經真機驗證的啟發式**（環境沒有方法自動按住滑鼠），
    /// 已在 C6 執行紀錄列為待人手確認。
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
                // 最後一個分頁被拖走：留一個空視窗沒有意義（Safari 也是關掉）。
                // controller 由 `WindowManager` 持有，所以 primary 仍然活著，
                // 下次 reopen 會再開一個分頁出來。
                window?.performClose(nil)
            }
        }
    }

    /// 主視窗被關掉之後再叫回來（Dock 圖示、`applicationShouldHandleReopen`）。
    ///
    /// 沒有分頁時要開一個：一個「有視窗但沒有分頁」的瀏覽器看起來像壞了，
    /// 而且沒有任何選單可以救它（⌘T 需要視窗的 responder chain）。
    func ensureVisible() {
        if store.count == 0 {
            openNewTab()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// 會話資料庫的位置。
    ///
    /// `SCOPE_SESSION_PATH` 只給診斷用：`kill -9` 那一段要一個用完即棄的檔案，
    /// 否則測試會覆寫使用者日常的分頁清單。
    private static func sessionPath() -> String {
        ProcessInfo.processInfo.environment["SCOPE_SESSION_PATH"]
            ?? SessionStore.defaultURL().path
    }

    /// 診斷檯用 `SCOPE_SESSION_OFF=1` 完全關掉會話（連檔案都不開）。
    ///
    /// 沒有這個開關的話，每一節診斷都會恢復上一節留下的分頁，而所有
    /// 「一開始只有一個分頁」的假設會連鎖失效 —— 加 C4 之後的回歸測試
    /// 就是這樣一次紅了 10 條，而產品其實是對的。
    /// `SCOPE_SESSION_OFF=0` 當成「開著」，方便在 2m 那一節覆寫。
    private static var sessionEnabled: Bool {
        guard let value = ProcessInfo.processInfo.environment["SCOPE_SESSION_OFF"] else {
            return true
        }
        return value == "0"
    }

    // MARK: - 會話恢復（C4）

    /// 啟動時把上一次的分頁清單建回來。
    ///
    /// 三個分支，每一個都要有明確的行為：
    /// - 讀不到（第一次啟動／檔案壞了）→ 開一個新分頁
    /// - 讀到但沒有分頁（上次是空視窗）→ 開一個新分頁
    /// - 讀到分頁 → 全部建回來，**只有 active 那一個真的載入**（SPEC §8.2）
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

    /// 把一份恢復計劃建成分頁。primary（`session.db`）與 secondary
    /// （`windows.json`，見 `WindowManager.restoreSecondaryWindows`）共用。
    func restoreTabs(_ plan: [SessionRestore.PlanEntry]) {
        store.restore(plan) { entry in
            // 只有 active 那一個用真引擎。其餘是 `HibernatedSurface`：
            // 沒有 renderer、沒有網絡請求 —— 這是「不是五個 renderer」的
            // 唯一保證，光靠「遲一點才載入」做不到。
            guard entry.isHibernated else { return self.surfaceFactory.make() }
            // 帶上上次的位置：這些分頁被切到時（`hydrate`）要用它捲回去。
            // `0` 傳成 `nil` —— 那一格的意思是「不知道」，而 0 的意思是
            // 「頂部」；啟動時兩者結果一樣，但狀態不可以混。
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
            // 位置要在**載入完成之後**才套用：頁面未載入時 `scrollTo` 沒有
            // 高度可以捲（會夾在 0），而那個 0 會被後來的載入覆蓋掉。
            if let entry = plan.first(where: { $0.isActive }), entry.scrollY > 0 {
                pendingRestoreScroll[active.id] = entry.scrollY
                // 同時告訴 registry：由現在到捲動套用為止，**目標**優先於
                // 頁面回報。沒有這一句的話，慢頁（實測 16 秒）在載入途中
                // 回報的 0 會被 5 秒自動寫入寫進資料庫，把記憶抹掉。
                scrolls.beginRestore(entry.scrollY, for: active.id)
                NSLog("[scope] 會話恢復：待捲回 %.0f（載入完成之後）", entry.scrollY)
            }
            active.surface.load(active.url)
        }
    }

    /// 被切到的休眠分頁要在這裡變成真引擎 —— 但**不是同一輪 runloop**。
    ///
    /// D7 的次序是「先 snapshot、後引擎」，而這一輪唯一的工作就是
    /// **確認 snapshot 仍然在畫面上**（它本來就在：分頁剛才才被切到前台）。
    /// 建引擎排到下一輪：反過來做的話，使用者按下切換的那一刻 snapshot 就
    /// 被換走，見到的是一片白 —— 而白畫面正是「切回去比唔切回去更差」的
    /// 那個情況。
    ///
    /// 判斷用 `DormantSurface`（protocol）而不是 `is HibernatedSurface`：
    /// C3 之後有兩種沒有引擎的 surface（有圖／冇圖），寫死其中一種就會出現
    /// 「切到一個顯示 snapshot 的分頁，它永遠不會載入」—— 而畫面上看起來
    /// 完全正常（那張圖就是那一頁）。
    ///
    /// 放在 `storeDidChange` 的最前面：那一個時間點「active 已經換了、
    /// 但 container 還沒重畫」，所以同一個函式之後會用對的 view 佈局。
    private func hydrateActiveTabIfNeeded() {
        guard let tab = store.activeTab, tab.surface is any DormantSurface else { return }
        // 已經有還原在飛：不要再開一個。`storeDidChange` 在還原期間會被叫
        // 很多次（載入開始、標題更新），每一次都開一個的話就會有兩個引擎。
        guard pendingWakes[tab.id] == nil else { return }

        var trace = WakeTrace(tabID: tab.id, startedAt: Date())
        trace.record(.snapshotShown, at: Date(), note: Self.dormantKind(of: tab.surface))
        pendingWakes[tab.id] = PendingWake(trace: trace,
                                           surface: nil,
                                           scrollTarget: tab.hibernated?.scrollY,
                                           timeout: nil)

        // 由現在到 `finishWake` 為止，目標位置優先於頁面回報（理由見
        // `ScrollRegistry.restoreTargets`）：新載入的頁面會先回報 0，
        // 而那個 0 經自動寫入會把使用者記得的位置抹掉。
        if let target = tab.hibernated?.scrollY, target > 0 {
            scrolls.beginRestore(target, for: tab.id)
        }

        // **先釘住這一層**。下一輪 `store.wake` 之後 `tab.surface` 會變成引擎，
        // 而 `container.sync` 見到「掛著的 view ≠ surface.view」就會把
        // snapshot 拆掉 —— 那正是白畫面那一幀的來源。
        container.setOverlay(tab.surface.view, for: tab.id)

        DispatchQueue.main.async { [weak self] in
            self?.beginWake(of: tab.id)
        }
    }

    static func dormantKind(of surface: any ContentSurface) -> String {
        if surface is SnapshotSurface { return "snapshot" }
        return "card"
    }

    // MARK: - 還原（M3 C4）

    private func beginWake(of id: UUID) {
        guard var wake = pendingWakes[id] else { return }
        // 使用者在這一輪之前已經切走：**不要為一個看不見的分頁建引擎**。
        // 建了它會一直活著（直到下一次休眠），而使用者根本沒有要求它回來。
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
        // 新引擎不知道這個分頁本來是手機視口。要在載入之前，第一個請求才有對的 UA。
        if let emulation = tab.viewport.emulation {
            engine.setViewportEmulation(emulation)
        }
        wake.surface = engine
        wake.trace.record(.engineCreated, at: Date())
        pendingWakes[id] = wake

        // 引擎的 view 要**真的掛進視窗**才會有第一幀（snapshot 蓋在它上面，
        // 所以使用者見到的仍然是圖，而引擎在下面安靜地載入）。
        storeDidChange()

        wake.trace.record(.loadStarted, at: Date())
        pendingWakes[id] = wake
        engine.load(url)

        // 5 秒放手。一個永遠載入不完的頁不應該令那個分頁永遠停在「還原中」。
        let work = DispatchWorkItem { [weak self] in
            self?.finishWake(id, outcome: .abandoned("5 秒內沒有載入完成"))
        }
        wake.timeout = work
        pendingWakes[id] = wake
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// 主 frame 載入完成：裝監聽器、必要時捲回位置、必要時完成喚醒。
    ///
    /// 三個用途共用一個入口，因為它們都只有這一個時機可用（見各自註解）。
    /// 次序：先裝監聽器（它們要搶在使用者動作之前），再處理位置。
    private func pageDidFinishLoading(_ id: UUID) {
        recordHistory(for: id, titleOnly: false)
        installFormWatch(for: id)
        installScrollWatch(for: id)

        // 會話恢復的 active 分頁：捲回上次離開時的位置。
        // 目標**不**在這裡移除：`applyScroll` 有最多 5 次重試，那 2 秒之內
        // 頁面可能還在回報 0，而自動寫入隨時會跑。要等套用完成才放手。
        if let target = pendingRestoreScroll[id] {
            guard target > 0,
                  let surface = store.tabs.first(where: { $0.id == id })?.surface else {
                pendingRestoreScroll[id] = nil
                scrolls.endRestore(for: id)
                return
            }
            // `pageDidFinishLoading` 對同一個分頁會來**兩次**（實測：`load(url)`
            // 之後 `about:blank` 的完成先到）。目標現在不再在送出去之前移除，
            // 所以要自己擋重複 —— 否則會捲兩次，而第二次可能蓋掉使用者在
            // 那 90ms 之內自己捲的位置。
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

    /// 頁面回報了一次捲動位置（`console.log('SCOPE:0:…')`）。
    ///
    /// 要由 surface 找回分頁：回報是「這個頁面說的」，而我們要記在分頁上。
    /// 線性搜尋（最多 100 個）在每秒最多三次的頻率下不值得一個索引。
    private func noteScrollReport(_ surface: any ContentSurface, raw: String) {
        guard let tab = store.tabs.first(where: { $0.surface === surface }) else { return }
        scrolls.noteReport(raw, for: tab.id)
        // 位置也是會話的一部分。只有位置變了（沒有切分頁、標題沒有改）的時候
        // 也要在停手幾秒之後寫一次 —— 沒有這一句，「捲了很久 → crash」會
        // 失去整段位置，而使用者的感覺與「回到頂部」一樣（C6 的發現 1 說
        // ⌘Q 那條路問不到引擎，所以「一直記」是唯一的路，而「一直記」還要
        // 「記得寫下去」）。
        //
        // `noteChange` 是合併式節流：最多每 5 秒一次寫入，不是每個回報一次。
        session.noteChange()
    }

    /// 頁面載入完成之後，把捲動監聽器裝上（M3 C6）。
    ///
    /// 與 `installFormWatch` 同一個時機與同一個重試理由（載入完成之後的
    /// 第一個 `ExecuteJavaScript` 會被引擎丟掉）。監聽器只裝一次（JS 那邊
    /// 有 `__scopeScrollWatch` 守衛），所以重試是安全的。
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
                // 有回覆就代表裝好了（`scroll:installed` 或 `scroll:already`）。
                guard raw == nil else { return }
                self?.installScrollWatch(for: id, attempt: attempt + 1)
            }
        }
    }

    /// 頁面載入完成之後，把表單監聽器裝上（M3 C5）。
    ///
    /// 為甚麼要搶在「第一次掃描」之前：`unsubmittedForm` 靠 `input` 事件
    /// 分辨「人打的」與「框架用 `el.value = x` 寫的」。監聽器若等到第一次
    /// 掃描（最多 30 秒之後）才裝，那段時間之內打的字全部看不到 ——
    /// 而那些字正是最需要保護的：剛打完、還沒送出。
    ///
    /// 為甚麼要排到下一輪才送：C4 實測，在 `didFinishLoading` 的同一個
    /// 回呼裡送 `ExecuteJavaScript` 會被引擎丟掉（回覆永遠不來）。所以先
    /// 延一格，失敗再試一次；兩次都不行就放棄（下一個頁面還有機會，而且
    /// 那時 `unsubmittedForm` 會是 `.unknown` → 不休眠，方向是安全的）。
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
                // 有回覆就代表監聽器裝好了（回覆是 `form:<n>`）。
                guard raw == nil else { return }
                self?.installFormWatch(for: id, attempt: attempt + 1)
            }
        }
    }

    /// 主 frame 載入完成（由 `TabStore.onLoadFinished` 轉來）。
    private func wakeDidFinishLoading(_ id: UUID) {
        guard var wake = pendingWakes[id], wake.trace.time(.loadFinished) == nil else { return }
        wake.trace.record(.loadFinished, at: Date())
        pendingWakes[id] = wake
        applyScrollThenShow(id)
    }

    /// 先捲到休眠時的位置，讀回確認，然後才把 snapshot 收起。
    ///
    /// **要重試**：在 `didFinishLoading` 的同一個回呼裡立刻送
    /// `ExecuteJavaScript`，那一下會被引擎丟掉（C4 實測：回覆永遠不來，
    /// 只等到逾時；而下一次呼叫在同一個頁面上完全正常）。不重試的話，
    /// 使用者見到的就是「還原之後回到頂部」，而所有斷言都會綠 ——
    /// 因為「讀不到」與「剛好是 0」在一個疏忽之下是同一個結果。
    ///
    /// 讀回還有一個用途：頁面比目標短時 `scrollTo` 會靜靜地夾住。重試幾次
    /// 之後仍然對不上，就是真的對不上（不是時序問題），照樣放手。
    private func applyScrollThenShow(_ id: UUID) {
        guard let wake = pendingWakes[id], let surface = wake.surface else {
            return finishWake(id, outcome: .shown)
        }
        guard let target = wake.scrollTarget, target > 0 else {
            // 不知道原本在哪（或者本來就在頂部）：不動頁面。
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

    /// `scrollTo` → 讀回 → 不對就重試，最多 5 次。
    ///
    /// 抽取出來的理由不是「少幾行」：還原（C4）與會話恢復（C6）走的是**同一個**
    /// 引擎行為，而那個行為有一個實測出來的怪癖 —— 在 `didFinishLoading`
    /// 同一個回呼裡送 `ExecuteJavaScript`，第一下會被丟掉（回覆永不來）。
    /// 兩處各寫一份的話，總有一份會忘記重試，而症狀是「偶爾回到頂部」。
    ///
    /// 完成時交回**讀到的值**（不是「有沒有送出去」）：`scrollTo` 沒有回傳值，
    /// 而頁面比目標短時它會靜靜地夾住。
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
                    // **我們自己送出去的位置，由我們自己記下來。**
                    //
                    // 不能等頁面回報：`scroll` 監聽器是在「載入完成之後
                    // 50ms」才裝上的，而這裡的 `scrollTo` 就在同一個回呼裡
                    // 發出 —— 那一下不會被回報。實測（C6 的破壞實驗）：
                    // 重啟之後畫面上位置是對的，但五秒後自動寫入把資料庫
                    // 寫成 0，於是**下一次**重啟回到頂部，而中間那一次
                    // 完全正常。這比「一開始就不還原」更難察覺。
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
            // 「套用過」與「對得上」是兩件事：這裡記的是**我們真的送出去並
            // 得到了答案**。對不對由 `scrollRestored` 判。
            if actual != nil { wake.trace.record(.scrollApplied, at: Date()) }
            pendingWakes[id] = wake
        }
        finishWake(id, outcome: .shown)
    }

    /// 收起 snapshot 那一層，記一份時序。**只會發生一次**（`pendingWakes`
    /// 已經取走）—— 逾時之後遲到的 `didFinishLoading` 不會再改寫紀錄。
    private func finishWake(_ id: UUID, outcome: WakeOutcome) {
        guard var wake = pendingWakes.removeValue(forKey: id) else { return }
        wake.timeout?.cancel()
        wake.timeout = nil
        // 還原結束（成功或放手）：回報重新話事。留在這裡的話，使用者還原
        // 之後自己捲走，我們會永遠寫一個過時的位置。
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
        // 只有在前台才需要重畫：背景分頁的那一層等它被切到時 `show` 會處理。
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

    // MARK: - 休眠的前置：活動時間與「離開那一刻的畫面」（C3）

    /// 分頁離開前台的那一刻，把它的畫面截下來。
    ///
    /// 為甚麼在這裡而不是休眠那一刻：見 `FrameCache` 檔頭。這一段的成敗
    /// 取決於**呼叫時機** —— 一定要在 `container.show(tab:)` 之前，
    /// 那時舊分頁仍然掛在視窗上。
    ///
    /// 三個「不做」都有理由：
    /// - 被關掉的分頁（已經不在 `store.tabs`）不截：它的 view 馬上就要拆。
    /// - 已經隱藏的分頁不截：`CGWindowListCreateImage` 截的是視窗，
    ///   隱藏的 view 不在上面，截到的會是**別的分頁**。
    /// - 截不到就保留舊的一張：舊圖至少是同一個網站，比「冇圖」好，
    ///   而且比「新圖但其實是隔壁分頁」好得多。
    private func captureLeavingTabIfNeeded() {
        guard let leaving = lastActiveID, leaving != store.activeID else { return }
        guard let tab = store.tabs.first(where: { $0.id == leaving }),
              let surface = tab.surface as? CEFSurface,
              surface.isBrowserCreated else { return }

        // 捲動位置與截圖無關，所以**排在截圖的守衛之前**：視窗被遮住時
        // 截不到圖，但 `window.scrollY` 仍然讀得到，而那正是還原要用的值。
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

    /// 讀「離開前台那一刻」的捲動位置。
    ///
    /// **為甚麼不在休眠那一刻才讀**：休眠的對象一定是背景分頁，而那時距離
    /// 使用者見到那一頁可能已經過了 15 分鐘。截圖是離開那一刻的，位置也要
    /// 是同一個瞬間 —— 否則還原之後「畫面是當時那一頁，位置不是當時那個位置」。
    ///
    /// 非同步、可能逾時。讀不到就記 nil（不是 0）：`nil` 代表「不知道原本
    /// 在哪」，還原時就不會去動頁面。
    private func captureLeavingScroll(for id: UUID, surface: CEFSurface) {
        let generation = scrolls.beginCapture(for: id)
        surface.evaluateJavaScript(ScrollCapture.readExpression) { [weak self] raw in
            self?.scrolls.completeCapture(raw, generation: generation, for: id)
        }
    }

    /// 更新每個分頁的活動時間。
    ///
    /// **只有「切換分頁」才會動它**。載入完成、標題更新、下載進度都會觸發
    /// `storeDidChange`，若那些也順手更新，一個每秒都在改標題的分頁（新聞站、
    /// 計時器）會永遠「剛剛才動過」—— 於是它永遠不休眠，而且完全看不出原因。
    private func noteActivity() {
        let now = Date()
        for tab in store.tabs where activity[tab.id] == nil {
            // 新分頁與會話恢復：起點是「現在」。保守的選擇 —— 一個用 ⌘-click
            // 在背景開出來、之後完全沒碰過的分頁也要等滿門檻，而不是立刻。
            activity[tab.id] = TabActivity(at: now)
        }
        guard let activeID = store.activeID, activeID != lastActiveID else { return }
        // 離開的那一個：它到**現在**為止都還在前台。
        if let leaving = lastActiveID { activity[leaving]?.noteForeground(at: now) }
        // 進來的那一個：計時由現在重新開始。
        if activity[activeID] == nil {
            activity[activeID] = TabActivity(at: now)
        } else {
            activity[activeID]?.noteForeground(at: now)
        }
        // 已經關掉的分頁不會再出現在 store.tabs 裡，由 `onTabClosed` 清。
    }


    /// ⌘Q 之前寫最後一次，並標記為正常退出。
    ///
    /// 這是同步寫入（見 `SessionCoordinator.flush`）：非同步的工作會在
    /// 進程結束時被殺掉，而那一刻正是最需要寫入的時候。
    func prepareForTermination() {
        session.flush(cleanExit: true)
    }

    // MARK: - 自我重啟與多視窗恢復

    /// `windows.json` 的位置。會話關掉時（診斷檯）是 nil：不讀也不寫。
    static var windowSessionStore: WindowSessionStore? {
        guard sessionEnabled else { return nil }
        return WindowSessionStore(url: WindowSessionStore.sibling(of: URL(fileURLWithPath: sessionPath())))
    }

    /// 這個視窗下次應該出現在哪。視口不跨啟動保存，所以手機視口要記進入之前的
    /// 桌面 frame（與 autosave 同一條規矩，見 `beginMobileFrame`）。
    var restorableFrame: NSRect? { savedDesktopFrame ?? window?.frame }

    /// 現在的分頁（網址、標題、捲動位置、哪一個 active）。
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
        /// 沒有引擎（休眠中／啟動時未載入）。面板要用它顯示「休眠中」而不是
        /// 「量不到」—— 後者在 M2 的語義裡是故障。
        let isDormant: Bool
        /// 「引擎眼中這個分頁正在忙」。＝ `isLoading` 或者**已叫了
        /// `load()` 但第一個載入事件還沒到**（新分頁的 renderer 起動要
        /// 幾百毫秒，那段時間 `isLoading` 仍然是 false）。
        ///
        /// 休眠守衛讀的是這一個，不是 `isLoading`。診斷若讀 `isLoading`
        /// 就會得出「分頁沒有在載入，為甚麼沒有休眠」這種假問題。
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

    // MARK: - 診斷：用量面板（C3）

    var debugObservationVisible: Bool { rootView.isObservationPanelVisible }

    /// 診斷用：面板與 hosting view 的外觀（深／淺色有沒有同步）。
    var debugPanelAppearance: String { rootView.observationPanel.debugAppearance }
    var debugObservationFeed: ObservationFeed { observation }

    /// 走與選單項完全相同的路徑（`toggleObservationPanel`）。
    func debugToggleObservationPanel() { toggleObservationPanel(nil) }
    func debugSetObservationPanel(_ visible: Bool) { setObservationPanelVisible(visible) }

    var debugPanelWidth: CGFloat { rootView.observationPanel.frame.width }
    var debugContentWidth: CGFloat { rootView.contentContainer.frame.width }
    var debugWindowContentWidth: CGFloat { window?.contentView?.bounds.width ?? 0 }
    /// 頁面視圖的實際 frame。面板推窄內容區之後，它必須跟著變窄 ——
    /// 否則「版面變窄」只是我們自己以為。
    var debugSurfaceViewWidth: CGFloat? { store.activeTab?.surface.view.frame.width }
    var debugFirstResponder: NSResponder? { window?.firstResponder }

    var debugPanelSortMode: PanelSortMode { rootView.observationStore.sortMode }
    func debugPanelSetSort(_ mode: PanelSortMode) { rootView.observationStore.sortMode = mode }

    /// 面板目前顯示的列（已排序）。
    ///
    /// 直接回 `PanelRow`，不另造一個 mirror struct：mirror 是第二份真相，
    /// 遲早會與真的那份不同步，而「測試驗的那份」與「畫面用的那份」一旦分開，
    /// 測試就只是在驗自己。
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

    /// 最近 N 次「真實更新」的耗時（可選：只看面板開著或關著的樣本）。
    func debugSettledSamples(panelVisible: Bool) -> [Double] {
        costLog.filter { $0.panelVisible == panelVisible }.map(\.milliseconds)
    }

    var debugPanelFocusedOrigin: String? {
        rootView.observationStore.navigator.focusedOrigin
    }

    /// 點第 `index` 行（與畫面的 `onTapGesture` 走同一個方法）。
    @discardableResult
    func debugPanelTapRow(_ index: Int) -> Bool {
        let rows = rootView.observationStore.visibleRows
        guard rows.indices.contains(index) else { return false }
        rootView.observationStore.openOrigins(tabID: rows[index].id)
        return true
    }

    /// 點來源清單的第 `index` 條。
    @discardableResult
    func debugPanelTapOrigin(_ index: Int) -> Bool {
        guard let row = rootView.observationStore.focusedRow,
              row.origins.indices.contains(index) else { return false }
        rootView.observationStore.openOrigin(row.origins[index].origin, tabID: row.id)
        return true
    }

    /// 點指定分頁那一行（不論它排在第幾）。
    @discardableResult
    func debugPanelTapRow(id: UUID) -> Bool {
        let rows = rootView.observationStore.visibleRows
        guard rows.contains(where: { $0.id == id }) else { return false }
        rootView.observationStore.openOrigins(tabID: id)
        return true
    }

    func debugPanelBack() { rootView.observationStore.back() }

    /// 目前面板顯示的單一來源（bytes／條數／份額）。nil = 不在清單裡。
    var debugPanelFocusedOriginDetail: (origin: String, bytes: UInt64, requests: Int,
                                        thirdParty: Bool, share: Double?)? {
        guard let origin = rootView.observationStore.focusedOrigin,
              let row = rootView.observationStore.focusedRow else { return nil }
        return (origin.origin, origin.bytes, origin.requestCount,
                origin.isThirdParty, row.share(ofOrigin: origin.bytes))
    }

    /// 面板顯示的總量。
    var debugPanelTotals: (bytes: UInt64, requests: Int, dropped: Int,
                           gaps: Int, consistent: Bool)? {
        guard let model = rootView.observationStore.model, let totals = model.totals else {
            return nil
        }
        return (totals.bytes, totals.requests, totals.droppedEvents,
                totals.sequenceGaps, model.isConsistent)
    }

    /// 強制走一次「排空 → 聚合 → 面板」的完整路徑（與 1Hz tick 相同）。
    func debugRefreshObservation() { observation.refreshNow() }
}

// MARK: - 休眠（M3 C3）

extension BrowserWindowController: HibernationWorker {

    /// 掃描時把「每一個分頁現在能不能睡」講清楚。
    ///
    /// **這一個函式是非同步的**（C5）：四個守衛的答案要問引擎，而問引擎
    /// 一定是非同步的（`ExecuteJavaScript`、`console.log` 回程）。同步版本
    /// 只能把它們留成 `.unknown` —— 那在 C3／C4 是對的（我們真的不知道），
    /// 但一直那樣就等於「產品永遠不會休眠」。
    ///
    /// 次序刻意是「先算便宜的、再問貴的」：已經有同步守衛攔住的分頁根本不
    /// 送去探測。那不只是省時間 —— 一個正在載入的分頁，問它 JS 只會拿到
    /// 「頁面未就緒」，而那個 `.unknown` 會蓋掉 `loading` 這個真正的原因，
    /// 令 log 與面板寫出誤導人的理由。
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
            // 已經休眠的分頁不是候選：它沒有 renderer 可以省。
            guard !(tab.surface is any DormantSurface) else { continue }
            // **從來沒有在前台顯示過的分頁，CEF 還沒有建立 browser**。
            // 它此刻的記憶體本來就是零，沒有東西可以省；而「休眠」它只會得到
            // 一個永遠失敗的動作（實測：每 0.3 秒試一次，44 次掃描 27 次失敗）。
            guard let engine = tab.surface as? CEFSurface, engine.isBrowserCreated else {
                continue
            }
            // 還原中的分頁不可以休眠：它的 snapshot 那一層正蓋在引擎上面，
            // 而把它休眠會令 `finishWake` 之後收起一層已經不存在的東西。
            guard pendingWakes[tab.id] == nil else { continue }
            // M5 M1：Agent 正在駕駛的分頁不可以休眠 —— 它通常在背景，
            // 而休眠會令 Agent 下一個讀取只拿到 `jsAvailable: false`。
            guard !tab.control.isAgentControlled else { continue }

            let isActive = tab.id == store.activeID
            // 沒有活動記錄 = 剛剛才建 = 0 秒。這一格刻意不是 `nil`：
            // `HibernationPolicy` 收的是 `TimeInterval`，而 0 在這裡的
            // 意思是「不夠久」，方向是安全的。
            let idleFor = activity[tab.id]?.idleDuration(now: now) ?? 0
            let hasActiveDownload = store.downloads.items.contains {
                $0.tabID == tab.id && !$0.phase.isTerminal
            }
            let findBarOpenWithQuery = tab.find.isOpen && !tab.find.query.isEmpty

            // 三種情況不必問 JS：在前台（永遠不會休眠）、不夠久（同上）、
            // 或者已經有同步守衛攔住（問了也改變不了結果）。
            // `isLoading` 要加上「已排導航但未開始」：新分頁的 renderer
            // 起動要幾百毫秒，那段時間 `didStartLoading` 還沒到，而掃描
            // 會把那個分頁當成閒置的空白頁（C5 實測：連一次請求都未送出
            // 就被休眠了）。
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
            // 沒有探測的分頁：四個引擎守衛是 `.unknown`，而它們已經被同步
            // 守衛或門檻攔住 —— 所以 `.unknown` 不會改變結果。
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

    /// 問一輪守衛。**永遠會回**（`GuardProbeBatch` 有自己的整體逾時）。
    private func probeGuards(for targets: [GuardProbeTarget]) async -> [UUID: EngineGuardAnswers] {
        guard !targets.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            let batch = GuardProbeBatch(targets: targets) { answers in
                continuation.resume(returning: answers)
            }
            // 這一行之前不可以有 `await`：`batch` 只活在這個 closure 裡，
            // 而 `start()` 會把「誰要回報」交給每一個 JS 回呼。
            batch.start()
        }
    }

    /// 真的休眠一個分頁。
    ///
    /// 次序：取圖 → 背景寫檔 → 換 surface（順便 `close()` 舊引擎）→ 等
    /// `OnBeforeClose`（最多 `closeTimeout`）。**任何一步失敗都要照樣休眠**，
    /// 只有「分頁不在了」與「store 拒絕」才算失敗（D2）。
    func hibernate(_ id: UUID,
                   reason: String,
                   completion: @escaping @MainActor (HibernationResult) -> Void) {
        waitForFrameThenHibernate(id, reason: reason, completion: completion, attempt: 0)
    }

    /// 等「離開前台那一張圖」編碼完才動手。
    ///
    /// 最多等 4 × 50ms = 200ms。等不到就照樣休眠（D2：冇圖照樣休眠，用
    /// 文字卡片）—— 不可以因為一張圖而卡住佇列，那是「為了好看的畫面
    /// 而令記憶體回不去」。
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

        // 前台分頁永遠不應該走到這裡。不 assert（那會令一個已經很壞的情況
        // 變成 crash），但一定要留下證據 —— 這個計數是 soak 的斷言對象。
        if store.activeID == id {
            activeHibernationCount += 1
            NSLog("[scope] 休眠：**前台**分頁 %@ 被休眠（政策第一條應該攔住）",
                  String(id.uuidString.prefix(8)))
        }
        // 取走（不是複製）：這張圖只會用一次，留在 map 裡就會令「休眠分頁的
        // 額外記憶體」這條預算計漏。
        let frame = frames.take(for: id)
        // 與截圖同一個瞬間讀到的位置（見 `captureLeavingScroll`）。
        // nil = 不知道：`HibernatedState` 的註解寫明它與 0 是兩件事。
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
                // D2 的降級路徑：冇圖照樣休眠，畫面用文字卡片。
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

    /// 把已經編碼好的 PNG 寫進快照目錄。**在背景佇列做**：一次寫入 + 目錄
    /// 建立 + `prune` 的 stat 全部是同步 I/O，放在主執行緒就是一次可見的停頓。
    private func writeSnapshot(_ frame: FrameCache.Frame?,
                               name: String?,
                               completion: @escaping @MainActor (String?) -> Void) {
        guard let frame, let name else { return completion(nil) }

        // GCD 的 block 是 `@Sendable`，而 `Data`／`URL` 本身是 Sendable；
        // 要跨過去的是那個 main-actor 的回呼。包一層盒子。
        final class Box: @unchecked Sendable {
            let data: Data
            let directory: URL
            let name: String
            let completion: @MainActor (String?) -> Void
            init(data: Data, directory: URL, name: String,
                 completion: @escaping @MainActor (String?) -> Void) {
                self.data = data
                self.directory = directory
                self.name = name
                self.completion = completion
            }
        }
        let box = Box(data: frame.data, directory: snapshots.directory, name: name,
                      completion: completion)
        DispatchQueue.global(qos: .utility).async {
            let ok = SnapshotStore.writeEncoded(box.data, directory: box.directory, name: box.name)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if ok {
                        // 清理要回到主執行緒：`SnapshotStore` 的計數是主執行緒的。
                        // 目錄裡最多 40 個檔，一次 stat 全部 < 1ms。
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

    /// 等 CEF 回報 `OnBeforeClose`。
    ///
    /// **一定要輪詢，不可以等固定時間**：C0 實測同一個動作的完成時間由
    /// 0.06s 到 10.06s（OOPIF 的子 frame renderer 慢三個數量級），
    /// 而「等 0.2 秒就當它完成」會在慢的那一次量到「renderer 仍然在」。
    ///
    /// 逾時回 `false`，呼叫者照樣當休眠成功 —— 佇列不可以因為一個不回報的
    /// browser 停下來。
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
        // `.common`：休眠期間使用者可能開著選單（tracking mode），
        // 預設 mode 的 timer 那時不會 fire —— 於是「3 秒逾時」變成「選單關掉
        // 之後才計時」，而佇列會停在那裡。
        RunLoop.main.add(timer, forMode: .common)
        box.timer = timer
    }
}

// MARK: - 休眠診斷介面（M3 C3）

extension BrowserWindowController {

    /// 現在有幾個分頁沒有引擎（有圖或冇圖的休眠）。
    var debugDormantCount: Int { store.dormantCount }

    /// 逐個分頁的休眠狀態（診斷的斷言讀這一份）。
    struct DebugHibernationTab {
        let id: UUID
        let title: String
        let url: String
        let isActive: Bool
        let surfaceKind: String
        let state: HibernatedState?
        /// 上一次離開前台時的畫面還有沒有在快取（未休眠的分頁才有意義）。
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

    /// 容器裡掛著幾個 view。休眠分頁的舊 view 應該已經拆掉（`container.sync`），
    /// 所以「2 個休眠 + 1 個前景」應該只有 1 個。
    var debugInstalledViewCount: Int { container.installedCount }
    /// 容器實際掛著幾個 view（含 `installed`／`overlays` 都不再引用的孤兒）。
    var debugContainerSubviewCount: Int { container.subviewCount }

    var debugHibernationStats: (scans: Int, hibernated: Int, failed: Int,
                               unresponsive: Int, maxConcurrent: Int,
                               candidates: Int, busy: Bool) {
        (hibernation.scanCount, hibernation.hibernateCount, hibernation.failedCount,
         hibernation.unresponsiveCount, hibernation.maxConcurrent,
         hibernation.lastCandidateCount, hibernation.isHibernating)
    }

    /// 診斷用：把「未實作的守衛」當作安全，令休眠動作那條路真的走得完。
    ///
    /// **只可以在 `SCOPE_HIB_TEST` 之下呼叫。** 產品路徑沒有人會叫它 ——
    /// 這一行就是 C5 之前唯一的「假答案」入口，所以它留下 log。
    func debugAssumeUnansweredGuardsSafe() {
        hibernationUnansweredVerdict = .safe
        // 連引擎的答案一起關掉：這條路要驗的是「休眠動作」，不是守衛。
        hibernationUsesEngineAnswers = false
        NSLog("[scope] 診斷：未實作的守衛當作安全（C5 之前的臨時設定，產品不會這樣跑）")
    }

    func debugScanHibernation() { hibernation.scanNow() }

    /// 診斷用：丟掉某個分頁快取住的畫面（模擬「離開前台時截不到圖」）。
    ///
    /// 為甚麼要模擬而不是等它自然發生：真實的觸發條件是截圖失敗（視窗被遮住、
    /// 內容區還沒有 view、剛好在 resize）。那些都不可靠，而 D2 要求「冇圖照樣
    /// 休眠」那條路**必須**被走到 —— 否則它是一段永遠未測過的程式碼，
    /// 而它唯一的症狀會是「某一天有人的分頁變成空白卡片」。
    func debugDropFrame(for id: UUID) { frames.discard(for: id) }

    func debugHibernationFramePixel(for id: UUID) -> (r: Int, g: Int, b: Int)? {
        guard let frame = frames.peek(for: id) else { return nil }
        return FrameCache.centerPixel(of: frame.data)
    }

    /// 診斷用：開一個**背景**分頁（⌘-click 那條路），用來驗「從來沒有在前台
    /// 出現過的分頁，休眠時沒有 snapshot」。
    func debugOpenTabInBackground(url: URL) {
        let tab = store.newTab(url: url, select: false)
        tab.surface.load(url)
    }

    /// 診斷用：假一個「進行中的下載」。走的是真的 `DownloadCenter.begin`
    /// （與 CEF 回報時同一條路），所以守衛讀到的東西與真下載一模一樣。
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

    /// 診斷用：指定分頁的守衛答案（不經掃描，直接問）。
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
    /// 最後一次休眠的結果（C3 的診斷要讀「關閉回報幾秒」）。
    var debugHibernationLastResult: HibernationResult? { hibernation.lastResult }
}

extension BrowserWindowController {
    /// 診斷用：回復嚴格守衛（四個引擎守衛當未知 → 不會休眠任何分頁）。
    /// 用來把「設定階段」與「量測階段」分開，見 `HibernationDiagnostics`。
    func debugUseStrictGuards() {
        hibernationUnansweredVerdict = .unknown
        hibernationUsesEngineAnswers = false
    }

    /// 診斷用：用引擎真的答的四個守衛（C5 的 `guards2`）。
    func debugUseEngineGuards() {
        hibernationUsesEngineAnswers = true
    }
}

// MARK: - 還原診斷介面（M3 C4）

extension BrowserWindowController {

    var debugWakeTraces: [WakeTrace] { wakeTraces }
    var debugLastWakeTrace: WakeTrace? { wakeTraces.last }
    var debugWakeTraceTotal: Int { wakeTraceTotal }
    var debugPendingWakeCount: Int { pendingWakes.count }

    /// 還原的結果（C8 的 soak 判「還原放手 0 次」）。
    var debugWakeOutcomes: (shown: Int, abandoned: Int, lastReason: String?) {
        (wakeShownCount, wakeAbandonedCount, lastWakeAbandonReason)
    }

    /// 前台分頁被休眠的次數（產品永遠是 0）。
    var debugActiveHibernationCount: Int { activeHibernationCount }

    /// 每一個休眠分頁的狀態。G5 與 soak 用它驗三件事：網址仍然在、快照還在、
    /// 捲動位置有被記下來（`nil` 與 0 不同）。
    var debugHibernatedStates: [(id: UUID, url: String, title: String,
                                 snapshot: String?, scrollY: Double?)] {
        store.tabs.compactMap { tab in
            guard let state = tab.hibernated else { return nil }
            return (id: tab.id, url: state.url.absoluteString, title: state.title,
                    snapshot: state.snapshotName, scrollY: state.scrollY)
        }
    }

    /// 快照目錄（G5 要加總磁碟上的 PNG）。
    var debugSnapshotDirectory: URL { snapshots.directory }

    /// 診斷用：正在飛的那一次還原的時序（未終結）。驗「同一輪 runloop 之內
    /// 只有 snapshot 那一幀」靠它。
    func debugPendingWakeTrace(_ id: UUID) -> WakeTrace? { pendingWakes[id]?.trace }
    var debugPendingWakeIDs: [UUID] { Array(pendingWakes.keys) }
    var debugOverlayCount: Int { container.overlayCount }

    /// 某個分頁是否仍然蓋著「還原中」那一層。
    var debugOverlayIDs: [UUID] { container.overlayIDs }

    /// 診斷用：讀某個分頁的 `window.scrollY`（走與產品同一條 JS 通道）。
    func debugReadScrollY(at index: Int, completion: @escaping @MainActor (Double?) -> Void) {
        guard store.tabs.indices.contains(index) else { return completion(nil) }
        store.tabs[index].surface.evaluateJavaScript(ScrollCapture.readExpression) { raw in
            completion(ScrollCapture.parse(raw))
        }
    }

    /// 診斷用：把某個分頁捲到某個位置。這是**設定前提**，不是斷言。
    func debugScroll(toY y: Double, at index: Int, completion: @escaping @MainActor () -> Void) {
        guard store.tabs.indices.contains(index) else { return completion() }
        store.tabs[index].surface.evaluateJavaScript(ScrollCapture.script(toY: y)) { _ in
            completion()
        }
    }

    /// 診斷用：用**產品那條路**捲到某個位置（含重試），交回讀到的值。
    ///
    /// 與 `debugScroll` 的分別：那一個只送一次 `scrollTo`，撞到「載入完成後
    /// 第一個 `ExecuteJavaScript` 被丟掉」就會靜靜地停在 0 —— 而 0 與
    /// 「捲了但頁面不夠長」在断言上看起來一樣。這一條走 `applyScroll`，
    /// 所以診斷驗到的行為與使用者遇到的是同一條。
    func debugApplyScroll(toY y: Double, at index: Int,
                          completion: @escaping @MainActor (Double?) -> Void) {
        guard store.tabs.indices.contains(index) else { return completion(nil) }
        applyScroll(target: y, on: store.tabs[index].surface,
                    for: store.tabs[index].id, completion: completion)
    }

    /// 診斷用：休眠分頁記住的捲動位置（`nil` = 不知道）。
    func debugHibernatedScrollY(at index: Int) -> Double? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].hibernated?.scrollY
    }

    /// 診斷用：指定分頁的上一頁／下一頁能力（D9 的結構性事實）。
    func debugCanGoBack(at index: Int) -> Bool? {
        guard store.tabs.indices.contains(index) else { return nil }
        return store.tabs[index].surface.canGoBack
    }

    /// 診斷用：截一張整個視窗的圖（還原中那一層沒有 CEF 內容區可以裁）。
    /// 只用來**觀察**「切換那一刻畫面上是甚麼」，不用來斷言顏色。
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

    /// 診斷用：某個分頁現在是不是「引擎 view 掛著但被 overlay 蓋住」。
    ///
    /// 這是「先 snapshot、後引擎」在做甚麼的**直接觀察**：引擎已經在容器裡
    /// （所以它會載入、會有第一幀），而使用者見到的仍然是那一層圖。
    func debugIsEngineBehindOverlay(_ id: UUID) -> Bool {
        guard let tab = store.tabs.first(where: { $0.id == id }) else { return false }
        guard tab.surface is CEFSurface else { return false }
        return container.overlayView(for: id) != nil
    }
}

// MARK: - 守衛診斷介面（M3 C5）

extension BrowserWindowController {

    /// 診斷用：在指定分頁跑一段 JS，取回**原始**答案。
    ///
    /// 刻意用 `debugProbe`（原始字串）而不是 `evaluateJavaScript`（把
    /// 引擎的三句人話換成 nil）：C5 第一版就是用了後者，於是
    /// `String(expr)` 包不住的**多句表達式**（`a(); b()'` 那種寫法）
    /// 全部變成 nil，而 nil 的語義是「逾時」—— 整條測試紅在一個與守衛
    /// 無關的地方，而且看不出為甚麼。原始字串會直接寫 `__ERR__...`。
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

    /// 診斷用：把鍵盤焦點交給指定分頁的頁面內容。
    func debugFocusContent(at index: Int) {
        debugSurface(at: index)?.focusContent()
    }

    /// 診斷用：把文字**當成真的按鍵**送進頁面。
    ///
    /// 為甚麼不用 `el.value = "abc"` + 假造 `input` 事件：那正好驗不到
    /// 「使用者的輸入」與「程式的輸入」的分別 —— 而 C5 的表單守衛正是靠
    /// 這個分別運作的。假造事件會令守衛看起來能用，而真實打字卻可能不會
    /// 觸發（例如輸入法、或者 CEF 把事件送進另一個 frame）。
    ///
    /// 事件經 `NSApp.postEvent` 放入隊列：只有那樣 `NSApp.currentEvent`
    /// 才會是它（`FindDiagnostics` 的註解記過同一件事）。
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

    /// 診斷用：按掉指定分頁的 JS 對話盒（等於使用者按第一個按鈕）。
    func debugDismissJSDialog(at index: Int) {
        debugSurface(at: index)?.debugDismissJSDialog()
    }

    /// 診斷用：指定分頁的 JS 對話盒狀態（開著／出現過幾次）。
    func debugJSDialog(at index: Int) -> (open: Bool, count: Int) {
        guard let surface = debugSurface(at: index) else { return (false, 0) }
        return (surface.hasOpenJSDialog, surface.jsDialogCount)
    }

    /// 診斷用：某個分頁的四個引擎守衛答案（**即時探測一次**，不經掃描）。
    ///
    /// 掃描那一條路會把「已經被同步守衛攔住」的分頁跳過不探測；要有另一個
    /// 入口直接問，否則「守衛說不安全」與「掃描根本沒有問」分不開。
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

    /// 診斷用：一輪守衛探測有沒有整體逾時過（探針自己卡住的話會加一）。
    var debugGuardProbeOverruns: Int { GuardProbeBatch.overruns }
}
