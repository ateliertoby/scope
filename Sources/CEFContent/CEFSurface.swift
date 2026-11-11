import AppKit
import CEFKit
import Content

/// `ContentSurface` 的 Chromium 實作。
///
/// 這一層要做的事只有三件：
/// 1. 把 CEF 的回呼翻譯成 `ContentSurfaceDelegate`（殼層只認這個）
/// 2. 處理「引擎未就緒」的排隊
/// 3. 讓 `view` 是一個殼層可以自由處置的普通 NSView
///
/// 第 3 點是刻意的：`ScopeBrowserView` 是 CEF 的父視圖，不能讓
/// `ContentContainerView` 的 hide / remove 直接碰到它。所以外面再包一層
/// 純容器，所有殼層的動作都只會動到容器。
@MainActor
public final class CEFSurface: NSObject, ContentSurface {

    public static let newTabTitle = "新分頁"

    private static let aboutBlank = URL(string: "about:blank")!

    // MARK: - ContentSurface

    public weak var delegate: (any ContentSurfaceDelegate)?

    /// 給 `ContentContainerView` 用的容器。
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

    /// 使用者眼中的網址。內部頁面（新分頁）也會映射回 `about:blank`，
    /// 不讓 `file:///…/newtab.html` 漏到 UI 上。
    private var logicalURL: URL?
    private var internalPageURL: URL?
    private var isClosed = false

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

    /// 繞過快取重載。給 C2 的對照用（見 `ObservationDiagnostics`）。
    public func reloadIgnoringCache() {
        browserView.reloadIgnoringCache()
    }

    public func goBack() {
        browserView.goBack()
    }

    public func goForward() {
        browserView.goForward()
    }

    // MARK: - C2：頁內搜尋

    /// `findNext == false` 開一個新搜尋（CEF 會由頁面開頭掃起），
    /// `true` 才是在同一個搜尋裡前後跳。
    public func find(_ text: String, forward: Bool, findNext: Bool) {
        guard !isClosed else { return }
        // matchCase 暫時固定 false：find bar 沒有 Aa 切換，而「有切換但沒接線」
        // 比「沒有切換」更差 —— 使用者會以為自己開了區分大小寫。
        browserView.findText(text, forward: forward, matchCase: false, findNext: findNext)
    }

    public func stopFinding() {
        guard !isClosed else { return }
        browserView.stopFinding(withSelectionCleared: true)
    }

    /// 取消下載。真正的清理（刪半個檔案）在 store 那邊 ——
    /// 這一層只負責叫引擎停。
    public func cancelDownload(id: UInt32) {
        guard !isClosed else { return }
        browserView.cancelDownload(withID: id)
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true

        // 只要引擎在跑就抓住自己：browser 可能已經建立、也可能是「建立中」
        // （`CreateBrowser` 已送出、`OnAfterCreated` 未到）。後者一樣要等關閉
        // 完成才放手，否則 surface 先死、CEF 之後回呼到已釋放的 client。
        // 從未建立的個案會在 `closeBrowser` 裡同步走完，這裡的 retain 立刻被
        // `scopeBrowserDidClose` 抵銷，不會殘留。
        if CEFEngine.isRunning {
            CEFTeardown.retain(self)
        }
        browserView.closeBrowser()
    }

    /// 把鍵盤焦點交給頁面。分頁切到前景時由 C2 呼叫。
    public func focusContent() {
        browserView.focusContent()
    }

    // MARK: - 內部頁面

    /// 新分頁的 HTML。放在 app bundle 的 `Contents/Resources/newtab.html`，
    /// 由 `scripts/build-app.sh` 複製進去。
    ///
    /// 找不到就回 nil，`load(about:blank)` 會退回真正的空白頁 —— 直接
    /// `swift run` 時就是這種情況，不應該因此壞掉。
    private static var newTabPageURL: URL? {
        Bundle.main.url(forResource: "newtab", withExtension: "html")
    }

    private var isShowingInternalPage: Bool {
        internalPageURL != nil
    }
}

// MARK: - CEF 回呼

/// 這些方法是 CEF 的 ObjC 協定要求，在 Swift 6 下必須是 `nonisolated`
/// （協定本身沒有 actor 標註）。但它們實際上都由 CEF 在 browser process 的
/// UI thread 呼叫，而在 macOS 上 UI thread 就是主執行緒。
///
/// 所以用 `MainActor.assumeIsolated` 直接進入主 actor，不做
/// `DispatchQueue.main.async`：後者會令「開始載入 → 完成載入」的順序在
/// 極快的情況下反轉，而且每一次回呼都多一次排隊。假設一旦不成立，
/// `assumeIsolated` 會立即 trap（而不是悄悄改壞 UI 狀態）—— 這是刻意的。
extension CEFSurface: ScopeBrowserViewDelegate {

    public nonisolated func scopeBrowserDidCreate(_ view: ScopeBrowserView) {
        MainActor.assumeIsolated {
            // browser 建立了，但這不代表要搶焦點：背景分頁也會走到這裡。
            // 真正把焦點交給頁面是 C2 的事（分頁切到前景時呼叫 focusContent）。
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
            // 啟動時間線的終點用「第一個分頁載入完成」，不是「視窗出現」：
            // 使用者要的是「見到內容」，而空白視窗不算。`StartupTrace` 內部
            // 只認第一次，所以後續分頁或導航不會覆蓋這個數字。
            StartupTrace.mark(.firstLoadEnd)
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
        // 計數由 CEFKit 那邊做（monotonic）；這裡只留一條人看得懂的痕跡。
        // 不呼叫 `delegate?.surfaceDidFail`：renderer 崩潰之後 CEF 會自己顯示
        // 「Aw, Snap!」或重載，把它當成一次普通的載入失敗會令 UI 顯示錯誤訊息
        // 又立刻被新頁面蓋掉 —— 看起來像閃了一下，查不到東西。
        NSLog("[scope] renderer 非正常結束 status=%d error=%d：%@", status, errorCode, message)
    }

    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         didFindWithIdentifier identifier: Int,
                                         count: Int,
                                         activeMatch activeMatchOrdinal: Int,
                                         final finalUpdate: Bool) {
        // 只搬數字，不搬 CefRect：殼層不需要知道高亮在畫面哪一格，
        // 而 window 座標傳出去一定有人會拿它跟 AppKit frame 比（上下翻轉）。
        let result = FindResult(identifier: identifier,
                                matchCount: count,
                                activeOrdinal: activeMatchOrdinal,
                                isFinal: finalUpdate)
        MainActor.assumeIsolated {
            delegate?.surface(self, didFind: result)
        }
    }

    // MARK: - C1：動作通道

    /// 右鍵選單要加哪些項目。**決定**在 `ContextMenuBuilder`（純函式、有單元測試），
    /// 這裡只做「線路格式 ↔ 型別」的翻譯。
    ///
    /// 這一段刻意**不進主 actor**：它只讀傳進來的字典、不碰任何 UI 狀態。
    /// `MainActor.assumeIsolated` 的回傳值必須是 `Sendable`，而
    /// `[[String: Any]]` 不是 —— 硬塞進去會編譯失敗（`type 'Any' does not
    /// conform to 'Sendable'`）。純計算放在 actor 外面反而是對的。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         contextMenuItemsForContext context: [String: Any]) -> [[String: Any]] {
        let snapshot = Self.snapshot(from: context)
        return ContextMenuBuilder.items(for: snapshot).map { item in
            ["command": item.command.rawValue,
             "title": item.title,
             "enabled": item.enabled]
        }
    }

    /// 使用者選了一個自訂項目。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         performContextMenuCommand command: Int,
                                         context: [String: Any]) -> Bool {
        // 網址用與「顯示選單」同一份判斷（`ContextMenuBuilder.url(for:in:)`）。
        // 這裡若重新由 context 自己挑一個網址，就會有一天兩邊不一致，
        // 而症狀是「選單寫連結 A，按下去開 B」，重現不了。
        guard let command = ContextMenuCommand(rawValue: command),
              let url = ContextMenuBuilder.url(for: command, in: Self.snapshot(from: context)) else {
            return false
        }
        return MainActor.assumeIsolated {
            switch command {
            case .openLinkInNewTab, .openImageInNewTab:
                delegate?.surface(self, requestOpenNewTab: url, foreground: true)
            case .copyLinkAddress, .copyImageAddress:
                copyToPasteboard(url.absoluteString)
            }
            return true
        }
    }

    /// 頁面要求開新分頁（`target="_blank"`、`window.open()`）。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         openURLInNewTab url: String,
                                         foreground: Bool) -> Bool {
        guard let target = URL(string: url) else {
            // 不能假裝處理了：回 false 讓 CEF 用它自己的方式開，
            // 至少內容看得見（而不是「按了完全沒有反應」）。
            NSLog("[scope] 新分頁請求的網址無法解析：%@", url)
            return false
        }
        return MainActor.assumeIsolated {
            delegate?.surface(self, requestOpenNewTab: target, foreground: foreground)
            return true
        }
    }

    // MARK: - C3：下載

    /// 引擎問「這次下載存去哪裡」。回 `nil` 代表取消。
    ///
    /// 兩個 `.mm` 已經在這一層之前把空字串補成 `download`，所以這裡只需要
    /// 處理「網址解析不了」與「殼層拒絕」兩種。
    public nonisolated func scopeBrowser(_ view: ScopeBrowserView,
                                         destinationForDownloadWithID id: UInt32,
                                         suggestedName: String,
                                         url: String) -> String? {
        guard let target = URL(string: url) else {
            // 沒有網址就沒有東西可下載。留一行痕跡，不要靜默。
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

    /// 引擎回報進度。數字原樣搬過去，**不在這裡判斷「完成與否」** ——
    /// 那三個 bool 的優先次序（完成先於 active）屬於 `DownloadUpdate`。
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

    /// 線路格式（ObjC 的 `NSDictionary`）→ 純值。
    ///
    /// 用 `ScopeContextMenuKey*` 常數而不是字串字面值：那兩個鍵在 ObjC++ 那邊
    /// 寫入、在這邊讀取，各寫一次字串就一定會有一天打錯，而打錯的症狀是
    /// 「情境永遠是空的」—— 看起來像 CEF 沒有把網址給我們。
    ///
    /// `nonisolated`：`@MainActor` 類別的 static 成員預設也是 MainActor，
    /// 而上面兩個方法要在 actor 外面叫它。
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

/// 載入失敗。保留 CEF 的原始訊息，不翻譯 —— 翻譯過的錯誤訊息更難查。
public struct SurfaceError: LocalizedError {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - 診斷

extension CEFSurface {
    /// 只給診斷用：browser 是否真的建立了。
    public var isBrowserCreated: Bool { browserView.isBrowserCreated }

    /// 只給診斷用：`OnBeforeClose` 到了沒有（引擎真的放掉了這個 browser）。
    public var debugDidClose: Bool { browserView.didClose }

    /// 只給診斷用：`WasHidden`。M3 C0 用它量「隱藏」與「關閉」的差別。
    public func debugSetHidden(_ hidden: Bool) {
        browserView.setBrowserHidden(hidden)
    }

    /// CEF 的 browser id。M2 歸因主鍵 —— renderer 的握手訊息帶的是同一個值。
    public var browserIdentifier: Int { browserView.browserIdentifier }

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

    /// 在頁面執行一段 JS 表達式並取回 `String(結果)`。
    ///
    /// 這是 C2 唯一能客觀回答「打字有沒有真的進到 DOM」的方法：
    /// `GetText()` 看不到 `textarea.value`、`document.activeElement`、`scrollY`。
    public func debugProbe(_ expression: String, completion: @escaping @MainActor (String) -> Void) {
        browserView.probeJavaScript(expression) { result in
            MainActor.assumeIsolated {
                completion(result)
            }
        }
    }

    /// 診斷用：CEF 自己那層 view。焦點是否真的交給它，是輸入能不能用的分界線。
    public var debugContentResponderClass: String {
        guard let view = browserView.cefContentView else { return "nil（未建立）" }
        return String(describing: type(of: view))
    }

    /// 診斷用：同上，但要拿物件本身來比對 first responder。
    public var debugContentResponderView: NSView? {
        browserView.cefContentView
    }

    /// 診斷用：直接走一次「右鍵情境 → 選單項目」的線路格式。
    ///
    /// 這驗的是 Swift 與 ObjC++ 之間那一層：協定的 selector 對不上時，
    /// 不是編譯錯誤而是執行期 unrecognized selector（直接 crash），
    /// 所以要有東西真的叫一次。
    public func debugContextMenuItems(link: URL?, image: URL?) -> [[String: Any]] {
        scopeBrowser(browserView, contextMenuItemsForContext: Self.wire(link: link, image: image))
    }

    /// 診斷用：直接執行一個選單命令（等同使用者按下那一項）。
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
