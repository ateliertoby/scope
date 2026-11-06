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
    }

    func stopLoading() {}
    func reload() {}
    func goBack() {}
    func goForward() {}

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
}
