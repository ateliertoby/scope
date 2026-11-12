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

    private let mode: WindowMode
    private let store: TabStore
    private let surfaceFactory: SurfaceFactory
    private let rootView = BrowserRootView()

    /// 會話持久化。**在恢復完成之後**才開始追蹤變更（見 `restoreSession`）。
    private let session: SessionCoordinator

    /// 休眠分頁的畫面快照（M3）。目前只有「分頁關閉時刪檔」這一條路徑 ——
    /// 真正寫入是 C3 的 coordinator。
    let snapshots: SnapshotStore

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

    private var tabStrip: TabStripView { rootView.tabStrip }
    private var container: ContentContainerView { rootView.contentContainer }

    init(mode: WindowMode = .primary) {
        let factory = SurfaceFactory()
        let store = TabStore(makeSurface: { factory.make() })
        let session = SessionCoordinator(path: Self.sessionPath(),
                                         enabled: mode == .primary && Self.sessionEnabled) { [store] in
            store.sessionSnapshot(cleanExit: false)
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
        window.minSize = NSSize(width: 640, height: 420)
        window.center()
        // 只有主視窗記住位置。secondary 若也記，第二個視窗會疊在主視窗上，
        // 而使用者會以為「拖出來的新視窗開了但裡面是空白」。
        if mode == .primary {
            window.setFrameAutosaveName("ScopeMainWindow")
        }

        self.mode = mode
        self.surfaceFactory = factory
        self.store = store
        self.session = session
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
        // 分頁關閉 → 刪掉它的休眠快照。六個 `store.close(id)` 呼叫點
        // 各自清理的話，總有一天漏一個，而症狀只是「目錄慢慢變大」。
        store.onTabClosed = { [weak self] id in
            self?.snapshots.deleteAll(for: id)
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

    private func storeDidChange() {        hydrateActiveTabIfNeeded()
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
            // find bar 是逐 tab 的：切過去要顯示那一頁自己的狀態，
            // 不是把上一頁的 `3/17` 留在畫面上。
            syncFindBarForActiveTab()
            focusActiveContent()
        }

        // 最後才記「有東西變了」：這一步只會排一個五秒後的寫入，
        // 但放在前面就會連「hydrate 失敗」這種沒有內容變化的路徑也寫一次。
        session.noteChange()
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
    func debugSessionSnapshot() -> SessionSnapshot { store.sessionSnapshot(cleanExit: false) }
    func debugFlushSession(cleanExit: Bool) { session.flush(cleanExit: cleanExit) }
    /// 現在有幾個分頁是休眠的（沒有 renderer）。
    var debugHibernatedCount: Int {
        store.tabs.filter { $0.surface is HibernatedSurface }.count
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

        store.restore(plan) { entry in
            // 只有 active 那一個用真引擎。其餘是 `HibernatedSurface`：
            // 沒有 renderer、沒有網絡請求 —— 這是「不是五個 renderer」的
            // 唯一保證，光靠「遲一點才載入」做不到。
            entry.isHibernated
                ? HibernatedSurface(url: entry.url, title: entry.title)
                : self.surfaceFactory.make()
        }

        if let active = store.activeTab, !(active.surface is HibernatedSurface) {
            active.surface.load(active.url)
        }
    }

    /// 被切到的休眠分頁在這裡換成真引擎。
    ///
    /// 放在 `storeDidChange` 的最前面：那一個時間點「active 已經換了、
    /// 但 container 還沒重畫」，所以換完 surface 之後同一個函式會用新的
    /// view 完成佈局。換到後面才做，就會先顯示一次休眠畫面再閃成頁面。
    private func hydrateActiveTabIfNeeded() {
        guard let tab = store.activeTab, tab.surface is HibernatedSurface else { return }
        let surface = surfaceFactory.make()
        guard store.replaceSurface(of: tab.id, with: surface) else { return }
        NSLog("[scope] 載入休眠分頁：%@", tab.url.absoluteString)
        surface.load(tab.url)
    }

    /// ⌘Q 之前寫最後一次，並標記為正常退出。
    ///
    /// 這是同步寫入（見 `SessionCoordinator.flush`）：非同步的工作會在
    /// 進程結束時被殺掉，而那一刻正是最需要寫入的時候。
    func prepareForTermination() {
        session.flush(cleanExit: true)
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
