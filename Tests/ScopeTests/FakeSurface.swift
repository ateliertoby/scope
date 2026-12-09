import AppKit
import Content

/// 測試用的內容層替身。刻意繼承 `NSView`，因為協定要求提供 `view`，
/// 這樣測試就能覆蓋「切換 tab 時 view 是否保留」的實際條件。
@MainActor
final class FakeSurface: NSView, ContentSurface {

    weak var delegate: (any ContentSurfaceDelegate)?

    var currentURL: URL?
    var title: String? = "Fake"
    var canGoBack = false
    var canGoForward = false

    var view: NSView { self }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    func load(_ url: URL) {
        currentURL = url
        inputLog.append("load:\(url.absoluteString)")
    }

    func stopLoading() {}
    func reload() { reloadCount += 1 }
    func goBack() { backCount += 1 }
    func goForward() { forwardCount += 1 }

    // MARK: - 頁內搜尋（C2）

    /// `(查詢字, forward, findNext)`。記下來，才可以斷言「按了下一個」
    /// 真的帶著 `findNext: true` 去打引擎 —— 這一格錯了，症狀是
    /// 「按了下一個，永遠停在第一個」，而且完全沒有錯誤訊息。
    private(set) var findCalls: [(text: String, forward: Bool, findNext: Bool)] = []
    private(set) var stopFindingCount = 0

    func find(_ text: String, forward: Bool, findNext: Bool) {
        findCalls.append((text, forward, findNext))
    }

    func stopFinding() {
        stopFindingCount += 1
    }

    // MARK: - 下載（C3）

    /// 被要求取消的 download id。用陣列而不是 Set：要能斷言「叫了兩次」
    /// 這種重複取消的情形（重複呼叫 CEF 的 `Cancel()` 雖然安全，
    /// 但代表 UI 有兩條路徑同時在取消同一件事）。
    private(set) var cancelledDownloadIDs: [UInt32] = []

    func cancelDownload(id: UInt32) {
        cancelledDownloadIDs.append(id)
    }

    // MARK: - 會話恢復（C4）

    /// 被關閉的次數。換 surface（休眠 → 真引擎）時舊的那個一定要收尾，
    /// 否則它的 renderer 會留在背景 —— 而那在畫面上完全看不出來。
    private(set) var closeCount = 0

    func close() {
        closeCount += 1
    }

    // MARK: - JS（M5 M2）

    /// 被執行過的 JS（依序）。
    private(set) var evaluatedScripts: [String] = []

    /// 同步回答 JS。`nil`（預設）= 一律回 nil，與協定預設實作一致 ——
    /// 既有測試靠「JS 讀不到」走 `jsAvailable: false`。
    var jsHandler: ((String) -> String?)?

    /// `true`：不立刻回答，把回呼留在 `pendingJS`，讓測試在中途改狀態
    /// （例如人類 Takeover）之後才放行。
    var deferJS = false
    private(set) var pendingJS: [(script: String, completion: @MainActor (String?) -> Void)] = []

    func evaluateJavaScript(_ expression: String, timeout: TimeInterval,
                            completion: @escaping @MainActor (String?) -> Void) {
        evaluatedScripts.append(expression)
        if deferJS {
            pendingJS.append((expression, completion))
            return
        }
        completion(jsHandler?(expression))
    }

    /// 放行最早的一個待答 JS。
    func resolveNextJS(_ result: String?) {
        guard !pendingJS.isEmpty else { return }
        let next = pendingJS.removeFirst()
        next.completion(result)
    }

    // MARK: - Agent 原生輸入（M5 M2）

    /// `false` = 模擬「引擎未就緒」。
    var inputReady = true
    private(set) var sentClicks: [(x: Int, y: Int, clickCount: Int)] = []
    private(set) var sentWheels: [(x: Int, y: Int, deltaX: Int, deltaY: Int)] = []
    private(set) var sentKeys: [(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16, modifiers: UInt32)] = []
    private(set) var sentTexts: [String] = []
    /// 所有輸入與導航的先後次序（`"click"`、`"key:8"`、`"text:..."`、`"load:..."`……）。
    private(set) var inputLog: [String] = []
    private(set) var reloadCount = 0
    private(set) var backCount = 0
    private(set) var forwardCount = 0

    func sendMouseClick(x: Int, y: Int, clickCount: Int) -> Bool {
        guard inputReady else { return false }
        sentClicks.append((x, y, clickCount))
        inputLog.append("click:\(x),\(y)")
        return true
    }

    func sendMouseWheel(x: Int, y: Int, deltaX: Int, deltaY: Int) -> Bool {
        guard inputReady else { return false }
        sentWheels.append((x, y, deltaX, deltaY))
        inputLog.append("wheel:\(deltaX),\(deltaY)")
        return true
    }

    func sendKeyPress(windowsKeyCode: Int, nativeKeyCode: Int, character: UInt16, modifiers: UInt32) -> Bool {
        guard inputReady else { return false }
        sentKeys.append((windowsKeyCode, nativeKeyCode, character, modifiers))
        inputLog.append("key:\(windowsKeyCode)")
        return true
    }

    func sendTextInput(_ text: String) -> Bool {
        guard inputReady else { return false }
        sentTexts.append(text)
        inputLog.append("text:\(text)")
        return true
    }

    // MARK: - CDP（M7 M1）

    var onDevToolsEvent: (@MainActor (String, Data) -> Void)?

    /// 回答 CDP 方法：`(method, paramsJSON) -> resultJSON`。`nil`（預設）= 一律失敗。
    var devToolsHandler: ((String, String?) -> String?)?
    private(set) var devToolsCalls: [(method: String, params: String?)] = []

    func executeDevToolsMethod(_ method: String, paramsJSON: String?, timeout: TimeInterval,
                               completion: @escaping @MainActor (String?) -> Void) {
        devToolsCalls.append((method, paramsJSON))
        completion(devToolsHandler?(method, paramsJSON))
    }

    /// 測試用：假裝引擎送來一個 CDP 事件。
    func emitDevTools(_ method: String, _ params: [String: Any]) {
        onDevToolsEvent?(method, try! JSONSerialization.data(withJSONObject: params))
    }

    // MARK: - 視口（M6）

    /// 依序收到的視口設定（`nil` = 清除）。
    private(set) var viewportEmulations: [ViewportEmulation?] = []

    func setViewportEmulation(_ emulation: ViewportEmulation?) {
        viewportEmulations.append(emulation)
        inputLog.append("viewport:\(emulation.map { "\($0.width)x\($0.height)" } ?? "none")")
    }
}
