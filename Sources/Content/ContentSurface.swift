import AppKit

/// 手機視口模擬的參數（M6 M1）。寬高是**已旋轉**的 CSS px。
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
///
/// M0 由 `StubSurface` 假裝發出；M1 之後由 `CEFSurface` 從 CEF 的
/// `CefLoadHandler` / `CefDisplayHandler` 轉發。殼層不需要知道差別。
@MainActor
public protocol ContentSurfaceDelegate: AnyObject {
    func surfaceDidStartLoading(_ surface: any ContentSurface)
    func surfaceDidFinishLoading(_ surface: any ContentSurface)
    func surfaceDidUpdateTitle(_ surface: any ContentSurface)
    func surfaceDidUpdateURL(_ surface: any ContentSurface)
    func surfaceDidFail(_ surface: any ContentSurface, error: any Error)

    /// surface 要求**開一個新分頁**。
    ///
    /// 三個來源，對殼層來說是同一個動作：
    /// - 頁面裡的 `target="_blank"` 連結
    /// - 頁面 JS 呼叫 `window.open()`
    /// - 右鍵「在新分頁開啟連結／圖片」
    ///
    /// 為什麼由 delegate 決定而不是 surface 自己做：surface 不知道自己在第幾個
    /// tab，也不應該知道。它只回報「有人要在新分頁開這個網址，要前景還是背景」，
    /// 「新分頁插在哪、要不要切過去」是 store 的事。
    ///
    /// `foreground == false` 代表背景開（例如 ⌘ 點連結）；請求本身沒有指定時
    /// 一律前景，與 Safari 一致。
    func surface(_ surface: any ContentSurface, requestOpenNewTab url: URL, foreground: Bool)

    /// 頁內搜尋有結果了（`CefFindHandler::OnFindResult`）。
    ///
    /// 回報的是「引擎找到幾個」，**不是**「find bar 該顯示甚麼」——
    /// 後者是 `FindState.summary` 的事，而且要有 `nil`（未到）與 `0`（沒有）
    /// 的分別。引擎那一層沒有資格決定 UI 上寫 `0/0` 還是 `…`。
    func surface(_ surface: any ContentSurface, didFind result: FindResult)

    /// 一次下載要開始了，問「存去哪裡」。回 `nil` 代表取消這次下載。
    ///
    /// **為甚麼由殼層決定路徑**：引擎不應該知道 `~/Downloads` 在哪，
    /// 而「同名加 ` (1)`」需要看真實的資料夾狀態 —— 那種 I/O 留在 Swift 側，
    /// .mm 那一層就永遠只有「傳話」。
    func surface(_ surface: any ContentSurface, destinationFor download: DownloadStart) -> URL?

    /// 下載進度。可能在下載開始之前就到（CEF 文件明言），所以實作必須容忍
    /// 「未知的 id」，而不是假設它一定存在。
    func surface(_ surface: any ContentSurface, didUpdate download: DownloadUpdate)
}

public extension ContentSurfaceDelegate {
    /// 預設是空的：不是每個 surface（M0 的 stub、日後的 hibernated tab）
    /// 都支援頁內搜尋，強迫它們寫一個空方法只是噪音。
    func surface(_ surface: any ContentSurface, didFind result: FindResult) {}

    /// 預設**拒絕**（回 nil）：沒有實作下載的 surface 不應該意外寫檔。
    /// 拒絕是安全的預設值，允許不是。
    func surface(_ surface: any ContentSurface, destinationFor download: DownloadStart) -> URL? {
        nil
    }

    func surface(_ surface: any ContentSurface, didUpdate download: DownloadUpdate) {}
}

// MARK: - 下載的線路型別

/// 引擎回報「有人要下載這個」。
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

/// 引擎回報的進度。三個「未知」都是負數（見 `Download` 的說明）。
public struct DownloadUpdate: Sendable, Equatable {
    public let id: UInt32
    /// 引擎**現在**正在寫的路徑。進行中是 `<目的地>.crdownload`，完成後才會
    /// 變成目的地本身 —— 這是清理殘骸時要知道的事實，不是實作細節。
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

    /// 由 CEF 的三個 bool 得出 phase。
    ///
    /// **先判斷 canceled／complete，最後才看 active。** 實測（`SCOPE_CEF_TRACE`，
    /// CEF 156）最後一次更新是 `active=0 complete=1 canceled=0`，所以這個次序
    /// 在此版本其實等價 —— 保留它是防禦性的：這三個 bool 的組合沒有文件保證，
    /// 而寫錯的後果是「完成的項目永遠停在 93%」這種看不出原因的錯。
    public var phaseHint: DownloadPhaseHint {
        if isCanceled { return .cancelled }
        if isComplete { return .completed }
        if isActive { return .inProgress }
        // 不 active、不 complete、不 canceled：CEF 沒有第四種情況，
        // 真的見到就當失敗 —— 比永遠停在「下載中」誠實。
        return .failed
    }
}

/// `DownloadUpdate.phaseHint` 的結果。**故意不用 `Browser` 的 `DownloadPhase`**：
/// Content 不知道 Browser 存在（依賴方向是 Browser → Content）。
public enum DownloadPhaseHint: Sendable, Equatable {
    case inProgress, completed, cancelled, failed
}

/// 引擎接縫。
///
/// 這是整個專案最重要的抽象：殼層（Shell）只透過這個協定跟「會渲染網頁的東西」溝通。
/// 驗收方式：M1 接上 Chromium 時，只應該新增一個實作（CEFSurface + 一條 .mm），
/// 而不改動 `Sources/Shell/` 任何一行。若到時要改 Shell，就是這個協定設計錯了。
@MainActor
public protocol ContentSurface: AnyObject {
    /// 要掛進 tab 容器的 view。windowed 模式下這會是 Chromium 的原生 view。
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

    /// 分頁被關閉時呼叫，由 surface 自己決定要釋放什麼。
    ///
    /// M0 的 `StubSurface` 沒有東西要放，所以預設實作是空的。M1 的
    /// `CEFSurface` 必須在這裡關掉 CEF 的 browser —— 否則關 tab 只是把 view
    /// 從畫面上拿走，renderer 進程仍然活著，記憶體不會回來。
    ///
    /// 這個方法是**非同步**的語義：CEF 收到 `CloseBrowser` 之後才會回報
    /// `OnBeforeClose`。實作要負責在自己還活著之前保住生命週期。
    func close()

    /// 把鍵盤焦點交給內容。
    ///
    /// 殼層會在三個時機呼叫：分頁切到前景、視窗成為 key window、以及
    /// 內容層剛完成建立。實作要負責「未就緒就排隊」，因為這三個時機
    /// 都可能早於引擎真正建立完成。
    ///
    /// M0 的 `StubSurface` 沒有東西可聚焦，所以預設實作是空的。
    func focusContent()

    /// 頁內搜尋（⌘F）。`findNext == false` 代表**開一個新搜尋**（換了字或者
    /// 重新打開 find bar）；`true` 代表在同一個搜尋裡前後跳。
    ///
    /// 這個區分是 CEF API 的一部分（`CefBrowserHost::Find` 的 `findNext`），
    /// 而且不是最佳化：`findNext: false` 會重設搜尋狀態並由頁面開頭掃起，
    /// 若前後跳也用 `false`，按「下一個」永遠停在第一個。
    func find(_ text: String, forward: Bool, findNext: Bool)

    /// 停止搜尋並**清掉高亮**（ESC）。留下黃色 highlight 比不關 find bar 更糟：
    /// 使用者會以為選取還在，按 ⌘C 卻拿到別的東西。
    func stopFinding()

    /// 在**主 frame** 執行一段 JS，取回 `String(結果)`。
    ///
    /// 回 `nil` = 拿不到答案：頁面未就緒、JS 拋錯、逾時。**三種都要回 nil**，
    /// 因為呼叫者要判斷的是「有沒有答案」，不是那句話怎麼寫。
    ///
    /// 這一條在 M3 之前叫 `debugProbe`，掛在 `CEFSurface` 上。休眠要用它讀
    /// `window.scrollY`，而那是**產品路徑**（不是診斷），所以提升到協定：
    /// 殼層只認得這個協定，不應該為了讀一個數字去 `as? CEFSurface`。
    ///
    /// 實作**必須有逾時**：這個呼叫用在兩條時間敏感的路徑上（分頁離開前台時
    /// 讀捲動位置、還原之後套用捲動位置），一個永遠不回來的回呼會令那兩條
    /// 路徑靜靜停住 —— 而症狀只是「偶爾有個分頁不還原」。
    func evaluateJavaScript(_ expression: String,
                            timeout: TimeInterval,
                            completion: @escaping @MainActor (String?) -> Void)

    /// 取消一次下載。
    ///
    /// 只管「叫引擎停」，**不負責刪檔** —— 刪檔是決定路徑的那一方（store）
    /// 的責任，因為只有它知道最終路徑與 `.crdownload` 的名字。
    /// 兩邊都刪就會有兩份清理邏輯，而其中一份一定會漏。
    func cancelDownload(id: UInt32)

    /// 打開這個分頁的開發者工具（⌥⌘I、右鍵「檢查元素」）。
    ///
    /// 沒有引擎的 surface（stub、休眠卡片）預設什麼都不做 —— 那裡沒有 DOM 可檢查。
    func showDevTools()

    /// 套用手機視口模擬；`nil` = 回復桌面。實作要負責「未就緒就排隊」。
    func setViewportEmulation(_ emulation: ViewportEmulation?)

    // MARK: Agent 原生輸入（M5 M2）
    //
    // 合成輸入直接交給引擎（CEF 的 `CefBrowserHost`），**不經** `NSApplication.sendEvent`，
    // 所以不會被當成人類的 Takeover。座標是 view 座標（左上原點、CSS px）。
    // 回 `false` = 沒有引擎可以收（未建立、休眠、stub）。

    func sendMouseClick(x: Int, y: Int, clickCount: Int) -> Bool
    /// delta 用引擎的語義（正 `deltaY` = 向上捲）。
    func sendMouseWheel(x: Int, y: Int, deltaX: Int, deltaY: Int) -> Bool
    /// `modifiers` 是 CEF 的 `cef_event_flags_t` 位元。
    func sendKeyPress(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16, modifiers: UInt32) -> Bool
    func sendTextInput(_ text: String) -> Bool

    // MARK: CDP（M7 M1）
    //
    // 引擎在背景（不開 DevTools 視窗）收的 Chrome DevTools Protocol 事件。
    // 只轉發 `Runtime.exceptionThrown`／`consoleAPICalled` 與 `Network.*` 的四個生命週期事件；
    // 參數是 CDP 的 `params`（UTF-8 JSON 原始 bytes），解析在 `Browser` 的 `CDPMessageParser`。

    var onDevToolsEvent: (@MainActor (String, Data) -> Void)? { get set }

    /// 執行一個 CDP 方法，回 `result` 的 JSON 字串。失敗、逾時、沒有引擎一律回 `nil`。
    /// `completion` 一定會被呼叫一次。
    func executeDevToolsMethod(_ method: String, paramsJSON: String?, timeout: TimeInterval,
                               completion: @escaping @MainActor (String?) -> Void)
}

public extension ContentSurface {
    /// 預設「答不出來」。沒有實作 JS 的 surface（stub、休眠卡片）回 nil 是
    /// **安全**的：呼叫者把 nil 當成「不知道」，而不知道就不會去動頁面。
    func evaluateJavaScript(_ expression: String,
                            timeout: TimeInterval,
                            completion: @escaping @MainActor (String?) -> Void) {
        completion(nil)
    }

    /// 預設逾時。1.5 秒的來源：CEF 那一層自己的逾時是 2 秒，而呼叫者要
    /// 比它早一步拿到「不知道」，否則「等引擎」與「放棄」會同時發生。
    ///
    /// 還原那一條路用**更短**的逾時（0.4s）：它會重試，而每一次重試都要
    /// 在 5 秒的還原預算之內。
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

    /// 預設**沒有引擎可以收**：沒有實作的 surface（stub、休眠卡片）絕不假裝成功。
    func sendMouseClick(x: Int, y: Int, clickCount: Int) -> Bool { false }
    func sendMouseWheel(x: Int, y: Int, deltaX: Int, deltaY: Int) -> Bool { false }
    func sendKeyPress(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16, modifiers: UInt32) -> Bool {
        false
    }
    func sendTextInput(_ text: String) -> Bool { false }

    /// 預設沒有 CDP：設了也不會有事件（stub、休眠卡片）。
    var onDevToolsEvent: (@MainActor (String, Data) -> Void)? {
        get { nil }
        set {}
    }

    func executeDevToolsMethod(_ method: String, paramsJSON: String?, timeout: TimeInterval,
                               completion: @escaping @MainActor (String?) -> Void) {
        completion(nil)
    }
}
