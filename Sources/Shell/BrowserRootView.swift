import AppKit

/// 視窗的根 view：只負責佈局與兩個子視圖。
///
/// **選單動作不在這裡**（原本在，2026-10-29 移走）。
/// 原因是一個實測到的 responder chain 陷阱：
///
/// 選單項目是 nil-target，AppKit 沿 responder chain 找實作該 selector 的物件。
/// 從一個 view 出發的鏈是 `view → superview… → contentView → window →
/// windowController → NSApp`，所以動作放在 contentView 上通常找得到。
/// **但只要 first responder 變成 `NSWindow` 本身**（關掉一個分頁、拆掉 CEF 的
/// 視圖之後就會這樣），鏈就變成 `window → windowController`，
/// **contentView 被跳過** —— 於是 ⌘T／⌘W 全部變成「按了沒反應」。
///
/// `NSWindowController` 永遠在鏈上（window 的 nextResponder 就是它），
/// 所以動作搬去那裡。這一條不是風格問題，是正確性問題。
///
/// 佈局**刻意不用 Auto Layout**：tab strip 與內容區的位置在 `layout()` 直接算。
/// 原因見 `TabStripView` 的註解 —— 用約束定位 strip 會令它在實機上完全不繪製。
@MainActor
final class BrowserRootView: NSView {

    let tabStrip = TabStripView()
    let contentContainer = ContentContainerView()
    let omnibox = OmniboxView()

    /// 標準 titlebar 高度。全尺寸內容視窗下，內容區從這裡開始向下。
    private var titlebarHeight: CGFloat {
        guard let window else { return 28 }
        return max(window.frame.height - window.contentLayoutRect.height, 0)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // 順序不能反：內容區是 layer-backed，若 strip（非 layer-backed）先加入，
        // 它會被合成漏掉而完全不可見。strip 必須最後加入、位於最上層。
        // 網址欄是內容區的浮層，所以夾在兩者之間：內容 → 網址欄 → strip。
        addSubview(contentContainer)
        addSubview(omnibox)
        addSubview(tabStrip)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()

        let topInset = titlebarHeight
        let stripHeight = TabStripView.height
        let contentHeight = max(bounds.height - topInset - stripHeight, 0)

        tabStrip.frame = NSRect(
            x: 0,
            y: bounds.height - topInset - stripHeight,
            width: bounds.width,
            height: stripHeight
        )
        contentContainer.frame = NSRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: contentHeight
        )

        // 網址欄貼在內容區上緣，左右留邊。它是浮層，不改變 contentContainer 的
        // 尺寸 —— 改變尺寸會令 CEF 收到 WasResized 並重新 layout 頁面。
        omnibox.frame = NSRect(
            x: OmniboxView.horizontalInset,
            y: contentHeight - OmniboxView.height - OmniboxView.topInset,
            width: max(bounds.width - OmniboxView.horizontalInset * 2, 0),
            height: OmniboxView.height
        )
    }
}
