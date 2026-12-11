import AppKit
import CEFKit
import Content

/// `ContentSurface` 的 Chromium 實作。
/// `view` 是外層的純容器：`ScopeBrowserView` 是 CEF 的父視圖，不能讓殼層的 hide／remove 直接碰到它。
@MainActor
public final class CEFSurface: NSObject, ContentSurface {

    public static let newTabTitle = "新分頁"

    private static let aboutBlank = URL(string: "about:blank")!

    // MARK: - ContentSurface

    public weak var delegate: (any ContentSurfaceDelegate)?

    public let view: NSView

    public var currentURL: URL? { logicalURL }

    public var canGoBack: Bool { browserView.canGoBack }
    public var canGoForward: Bool { browserView.canGoForward }

    public var title: String? {
        if isShowingInternalPage {
            return Self.newTabTitle
        }
        if let title = browserView.pageTitle, !title.isEmpty {
            return title
        }
        return logicalURL?.host()
    }

    // MARK: - 狀態

    private let browserView: ScopeBrowserView

    /// 頁面回報的捲動位置。傳原始字串：解析在 `Browser` 的 `ScrollCapture`，而 `CEFContent` 不依賴 `Browser`。
    /// 帶上 surface 自己，因為設定 handler 時分頁可能還不存在。
    public var scrollReportHandler: (((any ContentSurface), String) -> Void)?

    /// 頁面的 console 警告／錯誤。參數：surface、`"warning"`／`"error"`、訊息、來源網址、行號。
    public var consoleMessageHandler: (((any ContentSurface), String, String, String, Int) -> Void)?

    /// 批註 overlay 的 `SCOPE:PIN:<json>`。參數：surface、`PIN:` 之後的原始 JSON（未解析）。
    public var pinEventHandler: (((any ContentSurface), String) -> Void)?

    /// 背景 CDP 事件（method、`params` 的原始 JSON）。過濾在 `.mm`，解析在 `Browser`。
    public var onDevToolsEvent: (@MainActor (String, Data) -> Void)?

    /// CEF 的嚴重度 → bridge 的字串。低於 warning 回 nil（不收）。
    nonisolated static func consoleLevelName(_ level: Int) -> String? {
        switch level {
        case ScopeConsoleLevel.warning.rawValue: return "warning"
        case ScopeConsoleLevel.error.rawValue, ScopeConsoleLevel.fatal.rawValue: return "error"
        default: return nil
        }
    }

    /// 使用者眼中的網址。內部頁面映射回 `about:blank`，不讓 `file:///…/newtab.html` 漏到 UI 上。
    private var logicalURL: URL?
    private var internalPageURL: URL?
    private var isClosed = false

    /// 已呼叫 `load()` 但第一個載入事件還沒到。此時 `TabModel.isLoading` 仍是 false，
    /// 休眠守衛要靠它避免把等待導航的分頁當成閒置。
    private var pendingLoad = false

    /// 上一次 `load()` 要求的網址，用來分辨起始 `about:blank` 的完成事件（見 `scopeBrowserDidFinishLoading`）。
    private var pendingURL: URL?

    // MARK: - 建立

    public override init() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        container.wantsLayer = true
        container.autoresizingMask = [.width, .height]

        let browser = ScopeBrowserView(frame: container.bounds)
        browser.autoresizingMask = [.width, .height]
        container.addSubview(browser)

        self.view = container
        self.browserView = browser

        super.init()

        browser.delegate = self
        browser.scrollReportHandler = { [weak self] raw in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scrollReportHandler?(self, raw)
            }
        }
        browser.consoleMessageHandler = { [weak self] level, message, source, line in
            MainActor.assumeIsolated {
                guard let self, let name = Self.consoleLevelName(level) else { return }
                self.consoleMessageHandler?(self, name, message, source, line)
            }
        }
        browser.pinEventHandler = { [weak self] payload in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pinEventHandler?(self, payload)
            }
        }
        browser.devToolsEventHandler = { [weak self] method, params in
            MainActor.assumeIsolated {
                self?.onDevToolsEvent?(method, params)
            }
        }
        CEFSurfaceRegistry.add(self)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(engineDidStart),
            name: CEFEngine.didStartNotification,
            object: nil
        )

        if CEFEngine.isRunning, !CEFEngine.browserCreationDisabled {
            browserView.createBrowserIfNeeded()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func engineDidStart() {
        guard !CEFEngine.browserCreationDisabled else { return }
        browserView.createBrowserIfNeeded()
    }

    // MARK: - 導航

    public func load(_ url: URL) {
        guard !isClosed else { return }
        pendingLoad = true
        pendingURL = url

        if url == Self.aboutBlank, let page = Self.newTabPageURL {
            internalPageURL = page
            logicalURL = Self.aboutBlank
            delegate?.surfaceDidUpdateURL(self)
            delegate?.surfaceDidUpdateTitle(self)
            browserView.loadURLString(page.absoluteString)
            return
        }

        internalPageURL = nil
        logicalURL = url
        delegate?.surfaceDidUpdateURL(self)
        delegate?.surfaceDidUpdateTitle(self)
        browserView.loadURLString(url.absoluteString)
    }

    public func stopLoading() {
        browserView.stopLoading()
    }

    public func reload() {
        browserView.reload()
    }

    /// 繞過快取重載。
    public func reloadIgnoringCache() {
        browserView.reloadIgnoringCache()
    }

    public func goBack() {
        browserView.goBack()
    }

    public func goForward() {
        browserView.goForward()
    }

    public func showDevTools() {
        browserView.showDevTools()
    }

    // MARK: - CDP

    public func executeDevToolsMethod(_ method: String, paramsJSON: String?, timeout: TimeInterval,
                                      completion: @escaping @MainActor (String?) -> Void) {
        guard !isClosed else { return completion(nil) }
        browserView.executeDevToolsMethod(method, paramsJSON: paramsJSON, timeout: timeout) { result in
            MainActor.assumeIsolated {
                completion(result)
            }
        }
    }

    // MARK: - 視口模擬

    public func setViewportEmulation(_ emulation: ViewportEmulation?) {
        guard !isClosed else { return }
        guard let emulation else {
            browserView.clearViewportEmulation()
            return
        }
        browserView.setViewportEmulationWidth(emulation.width,
                                              height: emulation.height,
                                              deviceScaleFactor: emulation.deviceScaleFactor,
                                              mobile: emulation.isMobile,
                                              userAgent: emulation.userAgent,
                                              touch: emulation.touchEnabled)
    }

    // MARK: - 頁內搜尋

    /// `findNext == false` 開一個新搜尋，`true` 在同一個搜尋裡前後跳。
    public func find(_ text: String, forward: Bool, findNext: Bool) {
        guard !isClosed else { return }
        // find bar 沒有區分大小寫的選項，固定 false。
        browserView.findText(text, forward: forward, matchCase: false, findNext: findNext)
    }

    public func stopFinding() {
        guard !isClosed else { return }
        browserView.stopFinding(withSelectionCleared: true)
    }

    /// 只叫引擎停止；刪除未完成的檔案由 store 負責。
    public func cancelDownload(id: UInt32) {
        guard !isClosed else { return }
        browserView.cancelDownload(withID: id)
    }

    // MARK: - Agent 原生輸入（直接交給 CefBrowserHost）

    public func sendMouseClick(x: Int, y: Int, clickCount: Int) -> Bool {
        guard !isClosed else { return false }
        return browserView.sendMouseClickAt(x: x, y: y, clickCount: clickCount)
    }

    public func sendMouseWheel(x: Int, y: Int, deltaX: Int, deltaY: Int) -> Bool {
        guard !isClosed else { return false }
        return browserView.sendMouseWheelAt(x: x, y: y, deltaX: deltaX, deltaY: deltaY)
    }

    public func sendKeyPress(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16,
                             modifiers: UInt32) -> Bool {
        guard !isClosed else { return false }
        return browserView.sendKeyPress(withWindowsKeyCode: windowsKeyCode, nativeKeyCode: nativeKeyCode,
                                        character: character, modifiers: modifiers)
    }

    public func sendTextInput(_ text: String) -> Bool {
        guard !isClosed else { return false }
        return browserView.sendTextInput(text)
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true

        // 保住自己直到 `OnBeforeClose`，包括「建立中」的 browser，否則 CEF 會回呼已釋放的 client。
        // 從未建立的個案會在 `closeBrowser` 裡同步觸發 `scopeBrowserDidClose` 而立即釋放。
        if CEFEngine.isRunning {
            CEFTeardown.retain(self)
        }
        browserView.closeBrowser()
    }

    public func focusContent() {
        browserView.focusContent()
    }

    // MARK: - 內部頁面

    /// 新分頁的 HTML，由 `scripts/build-app.sh` 複製進 bundle。
    /// 找不到時（直接 `swift run`）回 nil，退回真正的空白頁。
    private static var newTabPageURL: URL? {
        Bundle.main.url(forResource: "newtab", withExtension: "html")
    }

    private var isShowingInternalPage: Bool {
        internalPageURL != nil
    }
}

// MARK: - CEF 回呼

/// 協定沒有 actor 標註，所以方法必須是 `nonisolated`；實際都在 CEF UI thread（＝主執行緒）呼叫。
/// 用 `assumeIsolated` 而不是 `DispatchQueue.main.async`，以保持回呼的次序。
extension CEFSurface: ScopeBrowserViewDelegate {

    public nonisolated func scopeBrowserDidCreate(_ view: ScopeBrowserView) {
        MainActor.assumeIsolated {
            // 不在這裡搶焦點：背景分頁也會走到這裡。
            delegate?.surfaceDidUpdateTitle(self)
        }
    }

    public nonisolated func scopeBrowserDidStartLoading(_ view: ScopeBrowserView) {
        MainActor.assumeIsolated {
            delegate?.surfaceDidStartLoading(self)
        }
    }

    public nonisolated func scopeBrowserDidFinishLoading(_ view: ScopeBrowserView) {
        MainActor.assumeIsolated {
            // 第一個載入走完了：之後 `isLoading` 就由引擎的事件決定。
            // 起始 `about:blank` 的完成事件可能在 `load(url)` 之後才到，不可以因它清掉旗標；
            // 網址不是空白才代表等待的頁面（包括轉址後）已完成。
            let pageURL = view.pageURL ?? ""
            let isBlank = pageURL.isEmpty || pageURL == "about:blank"
            let wantedBlank = pendingURL?.absoluteString == "about:blank"
            if wantedBlank || !isBlank {
                pendingLoad = false
                pendingURL = nil
                // 以第一個真正的頁面為終點。`StartupTrace` 只認第一次。
                StartupTrace.mark(.firstLoadEnd)
            }
            delegate?.surfaceDidFinishLoading(self)
        }
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView, didChangeTitle title: String?) {
        MainActor.assumeIsolated {
            delegate?.surfaceDidUpdateTitle(self)
        }
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView, didChangeURL url: String?) {
        MainActor.assumeIsolated {
            if let url, let parsed = URL(string: url) {
                if let internalPageURL, parsed == internalPageURL {
                    // 內部頁面：使用者看到的仍然是 about:blank。
                    logicalURL = Self.aboutBlank
                } else if parsed != Self.aboutBlank {
                    internalPageURL = nil
                    logicalURL = parsed
                }
            }
            delegate?.surfaceDidUpdateURL(self)
        }
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView, didFailLoadWithMessage message: String) {
        MainActor.assumeIsolated {
            // 失敗也算不再等待，否則分頁永遠不會休眠。
            pendingLoad = false
            pendingURL = nil
            delegate?.surfaceDidFail(self, error: SurfaceError(message: message))
        }
    }

    public nonisolated func scopeBrowserDidClose(_ view: ScopeBrowserView) {
        MainActor.assumeIsolated {
            CEFTeardown.release(self)
        }
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         didTerminateRendererWithStatus status: Int,
                                         errorCode: Int,
                                         message: String) {
        // 不呼叫 `surfaceDidFail`：CEF 會自己顯示「Aw, Snap!」或重載，錯誤訊息會一閃即逝。
        NSLog("[scope] renderer 非正常結束 status=%d error=%d：%@", status, errorCode, message)
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         didFindWithIdentifier identifier: Int,
                                         count: Int,
                                         activeMatch activeMatchOrdinal: Int,
                                         final finalUpdate: Bool) {
        // 不傳 CefRect：它是 CEF 座標，與 AppKit 上下翻轉。
        let result = FindResult(identifier: identifier,
                                matchCount: count,
                                activeOrdinal: activeMatchOrdinal,
                                isFinal: finalUpdate)
        MainActor.assumeIsolated {
            delegate?.surface(self, didFind: result)
        }
    }

    // MARK: - 動作通道

    /// 選單內容由 `ContextMenuBuilder` 決定，這裡只做格式轉換。
    /// 不進主 actor：`assumeIsolated` 的回傳值必須是 `Sendable`，而 `[[String: Any]]` 不是。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         contextMenuItemsForContext context: [String: Any]) -> [[String: Any]] {
        let snapshot = Self.snapshot(from: context)
        return ContextMenuBuilder.items(for: snapshot).map { item in
            ["command": item.command.rawValue,
             "title": item.title,
             "enabled": item.enabled,
             "atEnd": item.atEnd]
        }
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         performContextMenuCommand command: Int,
                                         context: [String: Any]) -> Bool {
        // 網址必須與顯示選單時用同一份判斷（`ContextMenuBuilder.url(for:in:)`）。
        guard let command = ContextMenuCommand(rawValue: command) else { return false }
        if !ContextMenuBuilder.requiresURL(command) {
            // 檢查右鍵那一點（view 座標）；沒有座標就只開 DevTools。
            let x = (context[ScopeContextMenuKeyX] as? NSNumber)?.doubleValue
            let y = (context[ScopeContextMenuKeyY] as? NSNumber)?.doubleValue
            return MainActor.assumeIsolated {
                if let x, let y {
                    browserView.showDevToolsInspectingPoint(NSPoint(x: x, y: y))
                } else {
                    showDevTools()
                }
                return true
            }
        }
        guard let url = ContextMenuBuilder.url(for: command, in: Self.snapshot(from: context)) else {
            return false
        }
        return MainActor.assumeIsolated {
            switch command {
            case .openLinkInNewTab, .openImageInNewTab:
                delegate?.surface(self, requestOpenNewTab: url, foreground: true)
            case .copyLinkAddress, .copyImageAddress:
                copyToPasteboard(url.absoluteString)
            case .inspectElement:
                showDevTools()
            }
            return true
        }
    }

    /// 頁面要求開新分頁（`target="_blank"`、`window.open()`）。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         openURLInNewTab url: String,
                                         foreground: Bool) -> Bool {
        guard let target = URL(string: url) else {
            // 回 false 讓 CEF 用自己的方式開，內容至少看得見。
            NSLog("[scope] 新分頁請求的網址無法解析：%@", url)
            return false
        }
        return MainActor.assumeIsolated {
            delegate?.surface(self, requestOpenNewTab: target, foreground: foreground)
            return true
        }
    }

    // MARK: - 下載

    /// 引擎問下載的目的地。回 `nil` 代表取消。`suggestedName` 為空時 `.mm` 已補成 `download`。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         destinationForDownloadWithID id: UInt32,
                                         suggestedName: String,
                                         url: String) -> String? {
        guard let target = URL(string: url) else {
            NSLog("[scope] 下載的網址無法解析：%@", url)
            return nil
        }
        return MainActor.assumeIsolated {
            let start = DownloadStart(id: id, suggestedName: suggestedName, url: target)
            guard let destination = delegate?.surface(self, destinationFor: start) else {
                return nil
            }
            return destination.path
        }
    }

    /// 原樣轉發；完成與否由 `DownloadUpdate` 判斷。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         didUpdateDownloadWithID id: UInt32,
                                         currentPath: String,
                                         receivedBytes: Int64,
                                         totalBytes: Int64,
                                         speed: Int64,
                                         isActive: Bool,
                                         isComplete: Bool,
                                         isCanceled: Bool) {
        MainActor.assumeIsolated {
            delegate?.surface(self, didUpdate: DownloadUpdate(id: id,
                                                             currentPath: currentPath,
                                                             receivedBytes: receivedBytes,
                                                             totalBytes: totalBytes,
                                                             speed: speed,
                                                             isActive: isActive,
                                                             isComplete: isComplete,
                                                             isCanceled: isCanceled))
        }
    }

    /// `nonisolated`：`@MainActor` 類別的 static 成員預設也是 MainActor，而呼叫者在 actor 外面。
    private nonisolated static func snapshot(from wire: [String: Any]) -> ContextMenuContext {
        func url(_ key: String) -> URL? {
            guard let raw = wire[key] as? String, !raw.isEmpty else { return nil }
            return URL(string: raw)
        }
        return ContextMenuContext(linkURL: url(ScopeContextMenuKeyLinkURL),
                                  imageURL: url(ScopeContextMenuKeyImageURL))
    }

    private func copyToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}

/// 保留 CEF 的原始訊息，不翻譯。
public struct SurfaceError: LocalizedError {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - 診斷

extension CEFSurface {
    public var isBrowserCreated: Bool { browserView.isBrowserCreated }

    /// 診斷用：`OnBeforeClose` 是否已到（引擎真的放掉了 browser）。
    public var debugDidClose: Bool { browserView.didClose }

    /// 診斷用：`WasHidden`。
    public func debugSetHidden(_ hidden: Bool) {
        browserView.setBrowserHidden(hidden)
    }

    /// 與 renderer 握手訊息帶的 browser id 相同。
    public var browserIdentifier: Int { browserView.browserIdentifier }

    // MARK: - 休眠守衛

    /// 休眠守衛要把它當成「載入中」。
    public var hasPendingLoad: Bool { pendingLoad && !isClosed }

    /// 這一頁是不是 POST 的結果。沒有導航紀錄時回 `nil`（未知），不是 `false`。
    public var postDataNavigation: Bool? {
        guard browserView.hasVisibleNavigationEntry else { return nil }
        return browserView.hasPostDataNavigation
    }

    public var hasOpenJSDialog: Bool { browserView.hasOpenJSDialog }

    /// 單調遞增，診斷用。
    public var jsDialogCount: Int { browserView.jsDialogCount }

    /// 診斷用：按掉現在的對話盒（等於按第一個按鈕）。
    public func debugDismissJSDialog() { browserView.dismissOpenJSDialog() }

    public func debugFetchText(_ completion: @escaping @MainActor (String) -> Void) {
        browserView.fetchText { text in
            MainActor.assumeIsolated {
                completion(text)
            }
        }
    }

    public func debugWritePDF(to path: String, completion: @escaping @MainActor (Bool, String?) -> Void) {
        browserView.writePDF(toPath: path) { ok, message in
            MainActor.assumeIsolated {
                completion(ok, message)
            }
        }
    }

    /// 診斷用：在頁面執行一段 JS 表達式並取回 `String(結果)`。
    public func debugProbe(_ expression: String, completion: @escaping @MainActor (String) -> Void) {
        browserView.probeJavaScript(expression) { result in
            MainActor.assumeIsolated {
                completion(result)
            }
        }
    }

    /// 頁面未就緒、逾時、JS 拋錯一律回 `nil`。
    /// 自設逾時，因為 browser 在回覆前關閉時 ObjC 那一層可能不回呼。
    /// 在 `didFinishLoading` 回呼裡立刻執行的 JS 可能被引擎丟掉，呼叫者要重試。
    public func evaluateJavaScript(_ expression: String,
                                   timeout: TimeInterval,
                                   completion: @escaping @MainActor (String?) -> Void) {
        guard !isClosed else { return completion(nil) }

        // 回覆與逾時可能同時到，completion 只能觸發一次。
        final class Once: @unchecked Sendable {
            var fired = false
        }
        let once = Once()

        browserView.probeJavaScript(expression) { raw in
            MainActor.assumeIsolated {
                guard !once.fired else { return }
                once.fired = true
                completion(Self.interpretProbe(raw))
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout)) {
            MainActor.assumeIsolated {
                guard !once.fired else { return }
                once.fired = true
                completion(nil)
            }
        }
    }

    /// 把引擎的回程字串變成答案或 nil（未知）。空字串也當成未知。
    nonisolated static func interpretProbe(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.hasPrefix("__ERR__"),
              !trimmed.hasPrefix("(頁面未就緒)"),
              !trimmed.hasPrefix("(逾時)") else { return nil }
        return trimmed
    }

    /// 診斷用：CEF 內容 view 的類別名稱。
    public var debugContentResponderClass: String {
        guard let view = browserView.cefContentView else { return "nil（未建立）" }
        return String(describing: type(of: view))
    }

    /// 診斷用：用來比對 first responder。
    public var debugContentResponderView: NSView? {
        browserView.cefContentView
    }

    /// 診斷用：走一次「右鍵情境 → 選單項目」。selector 對不上只會在執行期 crash，所以要真的呼叫。
    public func debugContextMenuItems(link: URL?, image: URL?) -> [[String: Any]] {
        scopeBrowser(browserView, contextMenuItemsForContext: Self.wire(link: link, image: image))
    }

    /// 診斷用：直接執行一個選單命令。
    public func debugPerformContextMenuCommand(_ command: Int, link: URL?, image: URL?) -> Bool {
        scopeBrowser(browserView, performContextMenuCommand: command,
                     context: Self.wire(link: link, image: image))
    }

    private static func wire(link: URL?, image: URL?) -> [String: Any] {
        var wire: [String: Any] = [:]
        if let link { wire[ScopeContextMenuKeyLinkURL] = link.absoluteString }
        if let image { wire[ScopeContextMenuKeyImageURL] = image.absoluteString }
        return wire
    }
}
