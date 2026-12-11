import AppKit
import Browser
import Content

/// 一個視窗給 Agent bridge 的語境：讀取分頁資料，以及權限受限的分頁層級寫動作。
/// **不執行呼叫者提供的 JS**；只可以關 Agent 自己開、仍由 Agent 駕駛的分頁（見 `deleteTab`）。
@MainActor
final class AgentContextProvider {

    /// 背景 Autopilot 分頁不休眠，各佔一個 renderer；防止失控的 Agent 耗盡記憶體。
    static let maxAutopilotTabs = 8

    /// `status` 就是 bridge 回的 HTTP 狀態碼。
    enum TabControlError: Error, Equatable {
        case notFound
        case forbidden(String)
        case controlRequired(String)
        case quotaExceeded(String)
        /// 動作本身做不到（ref 過期、元素不可見／停用、引擎未就緒）。
        case actionFailed(String)

        var status: Int {
            switch self {
            case .notFound: return 404
            case .forbidden: return 403
            case .controlRequired: return 409
            case .actionFailed: return 422
            case .quotaExceeded: return 429
            }
        }

        var message: String {
            switch self {
            case .notFound: return "no such tab"
            case .forbidden(let message), .controlRequired(let message), .quotaExceeded(let message),
             .actionFailed(let message):
                return message
            }
        }
    }

    let consoles = TabConsoleStore()
    let devTools = TabDevToolsStore()

    /// 某分頁的錯誤數（console error + 失敗請求）變了。
    var onErrorCountChanged: (@MainActor (UUID) -> Void)?

    /// 會引發頁面活動的動作完成後，等這麼久才收集 `newErrors`。測試設 0。
    var actErrorSettleDelay: TimeInterval = 0.15

    let store: TabStore
    private let scrolls: ScrollRegistry
    let observation: () -> ObservationFeed?
    private let window: () -> NSWindow?
    private let content: () -> NSView?
    /// 全 app 共用一個。
    let pins: PinCoordinator

    /// `nil` = 用內建實作（`defaultCreateAgentTab`）。
    private let createAgentTabHook: (@MainActor (URL, Bool, TabControl) -> TabModel)?
    /// 殼層的關閉流程（最後一個分頁要順便關視窗）；`nil` = 直接 `store.close`。
    private let closeTabHook: (@MainActor (UUID) -> Void)?
    /// 殼層要順便調整視窗與工具列；`nil` = 只改分頁與引擎。
    private let applyViewportHook: (@MainActor (ViewportProfile, TabModel, Bool) -> Void)?
    /// 全 app 的 Autopilot 分頁數（`--new-window` 不可以繞過配額）；`nil` = 只數自己。
    private let autopilotTabCountHook: (@MainActor () -> Int)?

    init(store: TabStore,
         scrolls: ScrollRegistry,
         observation: @escaping () -> ObservationFeed?,
         window: @escaping () -> NSWindow?,
         content: @escaping () -> NSView?,
         pins: PinCoordinator = .shared,
         createAgentTab: (@MainActor (URL, Bool, TabControl) -> TabModel)? = nil,
         closeTab: (@MainActor (UUID) -> Void)? = nil,
         applyViewport: (@MainActor (ViewportProfile, TabModel, Bool) -> Void)? = nil,
         autopilotTabCount: (@MainActor () -> Int)? = nil) {
        self.store = store
        self.scrolls = scrolls
        self.observation = observation
        self.window = window
        self.content = content
        self.pins = pins
        self.createAgentTabHook = createAgentTab
        self.closeTabHook = closeTab
        self.applyViewportHook = applyViewport
        self.autopilotTabCountHook = autopilotTabCount
    }

    // MARK: - 收集

    func noteConsole(_ surface: any ContentSurface, level: String, message: String,
                     source: String, line: Int) {
        guard let tab = store.tabs.first(where: { $0.surface === surface }) else { return }
        consoles.append(ConsoleEntry(level: level, message: message, source: source, line: line),
                        for: tab.id)
        // CDP 也會記同一條（帶 stack）；`TabDevToolsStore` 負責去重。
        trackingErrorCount(tab.id) {
            devTools.recordConsoleFallback(level: level, message: message, source: source, line: line,
                                           for: tab.id)
        }
    }

    func noteDevToolsEvent(_ surface: any ContentSurface, method: String, params: Data) {
        guard let event = CDPMessageParser.parse(method: method, paramsJSON: params),
              let tab = store.tabs.first(where: { $0.surface === surface }) else { return }
        trackingErrorCount(tab.id) { devTools.recordCDPEvent(event, for: tab.id) }
    }

    private func trackingErrorCount(_ id: UUID, _ body: () -> Void) {
        let before = devTools.errorCount(for: id)
        body()
        if devTools.errorCount(for: id) != before { onErrorCountChanged?(id) }
    }

    func navigationStarted(_ id: UUID) {
        consoles.clear(for: id)
        trackingErrorCount(id) { devTools.clear(for: id) }
        observation()?.clearFailedRequests(for: id)
        // overlay 隨導航消失，它的 nonce 也一併作廢。
        if let surface = store.tabs.first(where: { $0.id == id })?.surface {
            pins.navigationStarted(surface)
        }
    }

    func tabClosed(_ id: UUID) {
        consoles.remove(tabID: id)
        devTools.remove(tabID: id)
        observation()?.clearFailedRequests(for: id)
    }

    // MARK: - 讀取

    private func info(_ tab: TabModel, index: Int) -> BridgeTabInfo {
        BridgeTabInfo(id: tab.id,
                      index: index,
                      title: tab.title,
                      url: tab.url.absoluteString,
                      isActive: tab.id == store.activeID,
                      isLoading: tab.isLoading,
                      isHibernated: tab.surface is any DormantSurface,
                      scrollY: tab.hibernated?.scrollY ?? scrolls.value(for: tab.id),
                      control: tab.control,
                      origin: tab.origin,
                      viewport: tab.viewport.label,
                      viewportPreset: tab.viewport.preset.rawValue)
    }

    private func tabInfo(id: UUID) -> (TabModel, BridgeTabInfo)? {
        guard let index = store.index(of: id) else { return nil }
        let tab = store.tabs[index]
        return (tab, info(tab, index: index))
    }

    func tabs() -> [BridgeTabInfo] {
        store.tabs.enumerated().map { info($1, index: $0) }
    }

    private var activeTabInfo: (TabModel, BridgeTabInfo)? {
        guard let tab = store.activeTab, let index = store.index(of: tab.id) else { return nil }
        return (tab, info(tab, index: index))
    }

    /// 休眠中或 JS 逾時只有中繼資料（`jsAvailable: false`）；沒有分頁回 nil。`completion` 一定會被呼叫一次。
    func activeContext(timeout: TimeInterval = 1.5,
                       completion: @escaping @MainActor (BridgeActiveContext?) -> Void) {
        guard let (tab, meta) = activeTabInfo else { return completion(nil) }
        context(tab, meta: meta, timeout: timeout, completion: completion)
    }

    /// 指定分頁的語境，前景、背景都可以。分頁不在回 nil。`completion` 一定會被呼叫一次。
    func tabContext(id: UUID, timeout: TimeInterval = 1.5,
                    completion: @escaping @MainActor (BridgeActiveContext?) -> Void) {
        guard let (tab, meta) = tabInfo(id: id) else { return completion(nil) }
        context(tab, meta: meta, timeout: timeout, completion: completion)
    }

    private func context(_ tab: TabModel, meta: BridgeTabInfo, timeout: TimeInterval,
                         completion: @escaping @MainActor (BridgeActiveContext?) -> Void) {
        guard !meta.isHibernated else {
            return completion(BridgeActiveContext(tab: meta, page: nil))
        }
        tab.surface.evaluateJavaScript(PageContextScript.extractExpression, timeout: timeout) { raw in
            completion(BridgeActiveContext(tab: meta, page: PageContextScript.parse(raw)))
        }
    }

    func activeErrors() -> BridgeErrorsPayload? {
        guard let (tab, _) = activeTabInfo else { return nil }
        return errors(for: tab)
    }

    func tabErrors(id: UUID) -> BridgeErrorsPayload? {
        store.tab(id: id).map(errors(for:))
    }

    /// 有 CDP 資料就用它（帶 stack、更完整），否則退回 console 回呼。
    func errors(for tab: TabModel) -> BridgeErrorsPayload {
        let cdpConsole = devTools.consoleEntries(for: tab.id, level: "warn", limit: TabConsoleStore.capacityPerTab)
        let console = cdpConsole.isEmpty
            ? consoles.entries(for: tab.id)
            : cdpConsole.map {
                ConsoleEntry(level: $0.level, message: $0.message, source: $0.source, line: $0.line,
                             timestamp: $0.timestamp, stack: $0.stack.isEmpty ? nil : $0.stack)
            }
        let network = devTools.hasNetworkCapture(for: tab.id)
            ? devTools.networkEntries(for: tab.id, failedOnly: true, limit: TabDevToolsStore.networkCapacity).map {
                FailedRequestEntry(url: $0.url, type: $0.type, httpStatus: $0.status,
                                   durationMS: $0.durationMS, timestamp: $0.timestamp)
            }
            : observation()?.failedRequests(for: tab.id) ?? []
        return BridgeErrorsPayload(tabID: tab.id, url: tab.url.absoluteString, console: console, network: network)
    }

    enum ScreenshotError: Error, Equatable {
        case windowUnavailable
        case captureFailed
        case encodingFailed
        case tabNotFound
        /// 截圖讀的是視窗的真實像素。**不會**為了截圖把背景分頁切到前景。
        case tabNotActive

        var status: Int {
            switch self {
            case .tabNotFound: return 404
            case .tabNotActive: return 409
            case .windowUnavailable, .captureFailed, .encodingFailed: return 503
            }
        }

        var message: String {
            switch self {
            case .windowUnavailable: return "window is hidden or minimized"
            case .captureFailed: return "capture failed"
            case .encodingFailed: return "png encoding failed"
            case .tabNotFound: return "no such tab"
            case .tabNotActive: return "tab must be active to capture screenshot"
            }
        }
    }

    // MARK: - 批註

    func pinList(status: PinStatus?, url: String?) -> BridgePinsPayload {
        BridgePinsPayload(pins: pins.list(status: status, url: url))
    }

    func pinShotPNG(id: String) -> Data? {
        pins.screenshotData(for: id)
    }

    func updatePin(id: String, patch: BridgePinPatch) throws -> PinEntry? {
        try pins.updatePin(id: id, status: patch.status, note: patch.note)
    }

    // MARK: - Autopilot 分頁

    /// `control`：`.autopilot`（Co-Pilot）或 `.fsd`，共用同一個配額。
    /// `resizeWindow`：前景分頁套用 `viewport` 時要不要連視窗一起調整（停靠時不要）。
    func createTab(url: URL, background: Bool, viewport: ViewportProfile? = nil,
                   resizeWindow: Bool = true,
                   control: TabControl = .autopilot) -> Result<BridgeTabInfo, TabControlError> {
        if let error = autopilotQuotaError { return .failure(error) }
        let resize = resizeWindow && !background
        let tab: TabModel
        if let createAgentTabHook {
            tab = createAgentTabHook(url, background, control)
            if let viewport { applyViewport(viewport, to: tab, resizeWindow: resize) }
        } else {
            tab = defaultCreateAgentTab(url: url, background: background, control: control) { tab in
                if let viewport { self.applyViewport(viewport, to: tab, resizeWindow: resize) }
            }
        }
        let index = store.index(of: tab.id) ?? max(store.count - 1, 0)
        return .success(info(tab, index: index))
    }

    /// 不可以再開的原因；`nil` = 可以。
    var autopilotQuotaError: TabControlError? {
        let own = store.tabs.filter { $0.control.isAgentControlled }.count
        guard max(own, autopilotTabCountHook?() ?? 0) >= Self.maxAutopilotTabs else { return nil }
        return .quotaExceeded("too many autopilot tabs (max \(Self.maxAutopilotTabs))")
    }

    private func applyViewport(_ profile: ViewportProfile, to tab: TabModel, resizeWindow: Bool) {
        if let applyViewportHook {
            applyViewportHook(profile, tab, resizeWindow)
        } else {
            tab.viewport = profile
            tab.surface.setViewportEmulation(profile.emulation)
        }
    }

    /// manual 分頁回 409：人類正在看的版面不可以突然變。
    func setViewport(id: UUID, profile: ViewportProfile,
                     resizeWindow: Bool) -> Result<BridgeViewportResult, TabControlError> {
        guard let tab = store.tab(id: id) else { return .failure(.notFound) }
        guard tab.control.isAgentControlled else {
            return .failure(.controlRequired("tab is in manual control"))
        }
        applyViewport(profile, to: tab, resizeWindow: resizeWindow)
        return .success(BridgeViewportResult(tabID: id, profile: profile))
    }

    /// `beforeLoad`：視口要在載入之前套用，第一個請求才有對的 UA。
    /// 背景分頁要**立刻**掛進容器（隱藏）：CEF 等 view 進了視窗才會建立 browser。
    private func defaultCreateAgentTab(url: URL, background: Bool, control: TabControl,
                                       beforeLoad: (TabModel) -> Void) -> TabModel {
        let tab = store.newTab(url: url, select: !background, origin: .agent, control: control)
        if background, let container = content() as? ContentContainerView {
            container.installHidden(tab: tab)
        }
        beforeLoad(tab)
        if url.absoluteString != BridgeCreateTabRequest.blank.absoluteString {
            tab.surface.load(url)
        }
        return tab
    }

    /// **只限** Agent 自己開、仍由 Agent 駕駛的分頁：不在 404 → 不是 Agent 開的 403 → 已被 Takeover 409。
    func deleteTab(id: UUID) -> Result<UUID, TabControlError> {
        guard let tab = store.tab(id: id) else { return .failure(.notFound) }
        guard tab.origin == .agent else { return .failure(.forbidden("cannot close user tab")) }
        guard tab.control.isAgentControlled else {
            return .failure(.controlRequired("tab is in manual control"))
        }
        if let closeTabHook {
            closeTabHook(id)
        } else {
            store.close(id)
        }
        return .success(id)
    }

    /// 視窗裡唯一一個尚未使用的空白分頁。
    var lonelyBlankTabID: UUID? {
        guard store.tabs.count == 1, let only = store.tabs.first,
              only.url.absoluteString == BridgeCreateTabRequest.blank.absoluteString,
              !only.isLoading,
              only.control == .manual else { return nil }
        return only.id
    }

    /// 必須在建立新分頁之後才叫，否則會令視窗關掉。
    func closeInitialBlankTab(id: UUID) {
        guard store.tabs.count > 1 else { return }
        if let closeTabHook {
            closeTabHook(id)
        } else {
            store.close(id)
        }
    }

    /// 交還控制權。冪等：已經是 manual 也算成功。
    func releaseTab(id: UUID) -> Result<BridgeTabInfo, TabControlError> {
        guard store.setControl(.manual, for: id) != nil, let (_, meta) = tabInfo(id: id) else {
            return .failure(.notFound)
        }
        return .success(meta)
    }

    /// 只有 active 分頁有像素可讀。
    func tabScreenshotPNG(id: UUID) -> Result<Data, ScreenshotError> {
        guard store.tab(id: id) != nil else { return .failure(.tabNotFound) }
        guard id == store.activeID else { return .failure(.tabNotActive) }
        return activeScreenshotPNG()
    }

    /// 經 `SnapshotCapture`，不需要螢幕錄製權限。
    func activeScreenshotPNG() -> Result<Data, ScreenshotError> {
        guard let window = window(), let content = content(),
              window.isVisible, !window.isMiniaturized
        else { return .failure(.windowUnavailable) }
        guard let image = SnapshotCapture.capture(window: window, content: content) else {
            return .failure(.captureFailed)
        }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { return .failure(.encodingFailed) }
        return .success(data)
    }
}
