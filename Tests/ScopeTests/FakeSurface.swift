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
}
