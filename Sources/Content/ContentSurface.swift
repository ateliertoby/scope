import AppKit

/// 手機視口模擬的參數。寬高是已旋轉的 CSS px。
public struct ViewportEmulation: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let deviceScaleFactor: Double
    public let isMobile: Bool
    /// 空字串 = 不覆寫 UA。
    public let userAgent: String
    public let touchEnabled: Bool

    public init(width: Int, height: Int, deviceScaleFactor: Double,
                isMobile: Bool, userAgent: String, touchEnabled: Bool) {
        self.width = width
        self.height = height
        self.deviceScaleFactor = deviceScaleFactor
        self.isMobile = isMobile
        self.userAgent = userAgent
        self.touchEnabled = touchEnabled
    }
}

/// 內容層回報給殼層的事件。
@MainActor
public protocol ContentSurfaceDelegate: AnyObject {
    func surfaceDidStartLoading(_ surface: any ContentSurface)
    func surfaceDidFinishLoading(_ surface: any ContentSurface)
    func surfaceDidUpdateTitle(_ surface: any ContentSurface)
    func surfaceDidUpdateURL(_ surface: any ContentSurface)
    func surfaceDidFail(_ surface: any ContentSurface, error: any Error)

    /// 要求開新分頁：`target="_blank"`、`window.open()`、右鍵「在新分頁開啟」。
    /// `foreground == false` 代表背景開（例如 ⌘ 點連結）；插入位置由 store 決定。
    func surface(_ surface: any ContentSurface, requestOpenNewTab url: URL, foreground: Bool)

    /// 頁內搜尋的原始結果；顯示方式由 `FindState.summary` 決定。
    func surface(_ surface: any ContentSurface, didFind result: FindResult)

    /// 下載要開始了，問目的地。回 `nil` 代表取消這次下載。
    func surface(_ surface: any ContentSurface, destinationFor download: DownloadStart) -> URL?

    /// 下載進度。可能在下載開始之前就到，必須容忍未知的 id。
    func surface(_ surface: any ContentSurface, didUpdate download: DownloadUpdate)
}

public extension ContentSurfaceDelegate {
    func surface(_ surface: any ContentSurface, didFind result: FindResult) {}

    /// 預設拒絕：沒有實作下載的 surface 不應該寫檔。
    func surface(_ surface: any ContentSurface, destinationFor download: DownloadStart) -> URL? {
        nil
    }

    func surface(_ surface: any ContentSurface, didUpdate download: DownloadUpdate) {}
}

// MARK: - 下載的線路型別

public struct DownloadStart: Sendable, Equatable {
    /// `CefDownloadItem::GetId()`。同一次 app 執行期內唯一。
    public let id: UInt32
    /// 伺服器建議的檔名（**未消毒**，可能含路徑分隔符）。
    public let suggestedName: String
    public let url: URL

    public init(id: UInt32, suggestedName: String, url: URL) {
        self.id = id
        self.suggestedName = suggestedName
        self.url = url
    }
}

/// `totalBytes`／`speed` 為負數代表未知。
public struct DownloadUpdate: Sendable, Equatable {
    public let id: UInt32
    /// 引擎現在正在寫的路徑：進行中是 `<目的地>.crdownload`，完成後才是目的地本身。
    public let currentPath: String
    public let receivedBytes: Int64
    public let totalBytes: Int64
    public let speed: Int64
    public let isActive: Bool
    public let isComplete: Bool
    public let isCanceled: Bool

    public init(id: UInt32,
                currentPath: String,
                receivedBytes: Int64,
                totalBytes: Int64,
                speed: Int64,
                isActive: Bool,
                isComplete: Bool,
                isCanceled: Bool) {
        self.id = id
        self.currentPath = currentPath
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.speed = speed
        self.isActive = isActive
        self.isComplete = isComplete
        self.isCanceled = isCanceled
    }

    /// 先判斷 canceled／complete，最後才看 active：三個 bool 的組合沒有文件保證。
    public var phaseHint: DownloadPhaseHint {
        if isCanceled { return .cancelled }
        if isComplete { return .completed }
        if isActive { return .inProgress }
        // 三個都是 false 不應該發生，當成失敗以免永遠停在「下載中」。
        return .failed
    }
}

/// 不用 `Browser` 的 `DownloadPhase`：依賴方向是 Browser → Content。
public enum DownloadPhaseHint: Sendable, Equatable {
    case inProgress, completed, cancelled, failed
}

/// 引擎接縫：殼層只透過這個協定與渲染網頁的引擎溝通。
@MainActor
public protocol ContentSurface: AnyObject {
    /// 要掛進 tab 容器的 view。
    var view: NSView { get }

    var delegate: (any ContentSurfaceDelegate)? { get set }

    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    var title: String? { get }
    var currentURL: URL? { get }

    func load(_ url: URL)
    func stopLoading()
    func reload()
    func goBack()
    func goForward()

    /// 分頁被關閉時呼叫，釋放引擎資源。CEF 的關閉是非同步的，實作要保住自己直到 `OnBeforeClose`。
    func close()

    /// 把鍵盤焦點交給內容。可能早於引擎建立完成，實作要負責排隊。
    func focusContent()

    /// 頁內搜尋。`findNext == false` 開一個新搜尋（由頁面開頭掃起），`true` 在同一個搜尋裡前後跳。
    func find(_ text: String, forward: Bool, findNext: Bool)

    /// 停止搜尋並清掉高亮。
    func stopFinding()

    /// 在主 frame 執行一段 JS，取回 `String(結果)`。頁面未就緒、JS 拋錯、逾時一律回 `nil`。
    /// 實作必須有逾時：休眠與還原的流程會等這個回呼。
    func evaluateJavaScript(_ expression: String,
                            timeout: TimeInterval,
                            completion: @escaping @MainActor (String?) -> Void)

    /// 只叫引擎停止，不刪檔；清理由決定路徑的 store 負責。
    func cancelDownload(id: UInt32)

    /// 沒有引擎的 surface 預設什麼都不做。
    func showDevTools()

    /// `nil` = 回復桌面。實作要負責「未就緒就排隊」。
    func setViewportEmulation(_ emulation: ViewportEmulation?)

    // MARK: Agent 原生輸入
    // 合成輸入直接交給引擎，**不經** `NSApplication.sendEvent`，所以不會被當成人類的 Takeover。
    // 座標是 view 座標（左上原點、CSS px）。回 `false` = 沒有引擎可以收。

    func sendMouseClick(x: Int, y: Int, clickCount: Int) -> Bool
    /// delta 用引擎的語義（正 `deltaY` = 向上捲）。
    func sendMouseWheel(x: Int, y: Int, deltaX: Int, deltaY: Int) -> Bool
    /// `modifiers` 原樣傳給 CDP（Alt=1、Ctrl=2、Meta=4、Shift=8）。
    func sendKeyPress(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16, modifiers: UInt32) -> Bool
    func sendTextInput(_ text: String) -> Bool

    // MARK: CDP
    // 背景 CDP 事件（不開 DevTools 視窗）。`Data` 是 `params` 的 UTF-8 JSON，由 `Browser` 的 `CDPMessageParser` 解析。

    var onDevToolsEvent: (@MainActor (String, Data) -> Void)? { get set }

    /// 執行一個 CDP 方法，回 `result` 的 JSON 字串。失敗、逾時、沒有引擎一律回 `nil`。
    /// `completion` 一定會被呼叫一次。
    func executeDevToolsMethod(_ method: String, paramsJSON: String?, timeout: TimeInterval,
                               completion: @escaping @MainActor (String?) -> Void)
}

public extension ContentSurface {
    /// 沒有 JS 引擎的 surface 回 nil（未知）。
    func evaluateJavaScript(_ expression: String,
                            timeout: TimeInterval,
                            completion: @escaping @MainActor (String?) -> Void) {
        completion(nil)
    }

    /// 預設逾時 1.5 秒，要短於 CEF 那一層自己的 2 秒逾時。
    func evaluateJavaScript(_ expression: String,
                            completion: @escaping @MainActor (String?) -> Void) {
        evaluateJavaScript(expression, timeout: 1.5, completion: completion)
    }

    func close() {}
    func focusContent() {}
    func find(_ text: String, forward: Bool, findNext: Bool) {}
    func stopFinding() {}
    func cancelDownload(id: UInt32) {}
    func showDevTools() {}
    func setViewportEmulation(_ emulation: ViewportEmulation?) {}

    /// 沒有引擎的 surface 一律回 `false`，不假裝成功。
    func sendMouseClick(x: Int, y: Int, clickCount: Int) -> Bool { false }
    func sendMouseWheel(x: Int, y: Int, deltaX: Int, deltaY: Int) -> Bool { false }
    func sendKeyPress(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16, modifiers: UInt32) -> Bool {
        false
    }
    func sendTextInput(_ text: String) -> Bool { false }

    /// 沒有引擎的 surface 不會有事件。
    var onDevToolsEvent: (@MainActor (String, Data) -> Void)? {
        get { nil }
        set {}
    }

    func executeDevToolsMethod(_ method: String, paramsJSON: String?, timeout: TimeInterval,
                               completion: @escaping @MainActor (String?) -> Void) {
        completion(nil)
    }
}
