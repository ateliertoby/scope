import AppKit
import Browser
import Content

/// 一個視窗給 Agent bridge 的唯讀語境（M4 M2）。
///
/// 為甚麼是獨立的類別而不是 `BrowserWindowController` 的 extension：
/// controller 的 `store`／`scrolls` 都是 private，extension 放在別的檔案就看不到；
/// 而把邏輯寫進那個 2,700 行的檔案正是計劃的紅線。controller 只負責建立它
/// 與三條接線（console 回呼、導航開始、分頁關閉）。
///
/// **只讀**：這裡沒有任何會改變分頁或頁面的動作，也不執行呼叫者提供的 JS。
@MainActor
final class AgentContextProvider {

    let consoles = TabConsoleStore()

    private let store: TabStore
    private let scrolls: ScrollRegistry
    private let observation: () -> ObservationFeed?
    private let window: () -> NSWindow?
    private let content: () -> NSView?
    /// M4 M3：批註（全 app 共用一個）。
    let pins: PinCoordinator

    init(store: TabStore,
         scrolls: ScrollRegistry,
         observation: @escaping () -> ObservationFeed?,
         window: @escaping () -> NSWindow?,
         content: @escaping () -> NSView?,
         pins: PinCoordinator = .shared) {
        self.store = store
        self.scrolls = scrolls
        self.observation = observation
        self.window = window
        self.content = content
        self.pins = pins
    }

    // MARK: - 收集

    func noteConsole(_ surface: any ContentSurface, level: String, message: String,
                     source: String, line: Int) {
        guard let tab = store.tabs.first(where: { $0.surface === surface }) else { return }
        consoles.append(ConsoleEntry(level: level, message: message, source: source, line: line),
                        for: tab.id)
    }

    /// 導航開始：上一頁的錯誤不屬於這一頁。
    func navigationStarted(_ id: UUID) {
        consoles.clear(for: id)
        observation()?.clearFailedRequests(for: id)
        // 舊頁面的批註 overlay 隨導航消失，它的 nonce 也一併作廢。
        if let surface = store.tabs.first(where: { $0.id == id })?.surface {
            pins.navigationStarted(surface)
        }
    }

    func tabClosed(_ id: UUID) {
        consoles.remove(tabID: id)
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
                      scrollY: tab.hibernated?.scrollY ?? scrolls.value(for: tab.id))
    }

    func tabs() -> [BridgeTabInfo] {
        store.tabs.enumerated().map { info($1, index: $0) }
    }

    private var activeTabInfo: (TabModel, BridgeTabInfo)? {
        guard let tab = store.activeTab, let index = store.index(of: tab.id) else { return nil }
        return (tab, info(tab, index: index))
    }

    /// 目前分頁 + 頁面語境。休眠中或 JS 逾時：只有中繼資料（`jsAvailable: false`）。
    /// 沒有分頁時回 nil。`completion` 一定會被呼叫一次。
    func activeContext(timeout: TimeInterval = 1.5,
                       completion: @escaping @MainActor (BridgeActiveContext?) -> Void) {
        guard let (tab, meta) = activeTabInfo else { return completion(nil) }
        guard !meta.isHibernated else {
            return completion(BridgeActiveContext(tab: meta, page: nil))
        }
        tab.surface.evaluateJavaScript(PageContextScript.extractExpression, timeout: timeout) { raw in
            completion(BridgeActiveContext(tab: meta, page: PageContextScript.parse(raw)))
        }
    }

    func activeErrors() -> BridgeErrorsPayload? {
        guard let (tab, _) = activeTabInfo else { return nil }
        return BridgeErrorsPayload(tabID: tab.id,
                                   url: tab.url.absoluteString,
                                   console: consoles.entries(for: tab.id),
                                   network: observation()?.failedRequests(for: tab.id) ?? [])
    }

    enum ScreenshotError: Error, Equatable {
        case windowUnavailable
        case captureFailed
        case encodingFailed

        var message: String {
            switch self {
            case .windowUnavailable: return "window is hidden or minimized"
            case .captureFailed: return "capture failed"
            case .encodingFailed: return "png encoding failed"
            }
        }
    }

    // MARK: - 批註（M4 M3）

    func pinList(status: PinStatus?, url: String?) -> BridgePinsPayload {
        BridgePinsPayload(pins: pins.list(status: status, url: url))
    }

    func pinShotPNG(id: String) -> Data? {
        pins.screenshotData(for: id)
    }

    /// 這是 bridge 唯一會寫的動作：只改 pin 的 `status`／`note`，然後重繪開著的頁面標記。
    func updatePin(id: String, patch: BridgePinPatch) throws -> PinEntry? {
        try pins.updatePin(id: id, status: patch.status, note: patch.note)
    }

    /// 內容區的真實像素（`SnapshotCapture`，不需要螢幕錄製權限）。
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
