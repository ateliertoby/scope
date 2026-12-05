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
    /// 頁內搜尋列（⌘F）。與網址欄同為浮層，但在右上角。
    let findBar = FindBarView()

    /// 用量面板的狀態。放在這裡而不是 controller：面板是「視窗的一部分」，
    /// 它的開關會改變佈局，所以與 `tabStrip`／`contentContainer` 同一層最自然。
    /// 資料由 `ObservationFeed` 注入，這一層不認識取樣器。
    let observationStore = ObservationPanelStore()
    let observationPanel: ObservationPanelView

    /// 下載面板（右下浮層）。與用量面板不同：它**不佔佈局空間**，
    /// 因為下載是短暫事件，不應該令頁面在開始／結束時左右跳兩次。
    let downloadsStore = DownloadsPanelStore()
    let downloadsPanel: DownloadsPanelView

    /// 標準 titlebar 高度。全尺寸內容視窗下，內容區從這裡開始向下。
    private var titlebarHeight: CGFloat {
        guard let window else { return 28 }
        return max(window.frame.height - window.contentLayoutRect.height, 0)
    }

    override init(frame frameRect: NSRect) {
        self.observationPanel = ObservationPanelView(store: observationStore)
        self.downloadsPanel = DownloadsPanelView(store: downloadsStore)
        super.init(frame: frameRect)
        wantsLayer = true
        // 順序不能反：內容區是 layer-backed，若 strip（非 layer-backed）先加入，
        // 它會被合成漏掉而完全不可見。strip 必須最後加入、位於最上層。
        // 網址欄是內容區的浮層，所以夾在兩者之間：內容 → 網址欄 → 面板 → strip。
        addSubview(contentContainer)
        addSubview(omnibox)
        // 候補清單緊接網址欄之後：在內容之上、在面板與 strip 之下。
        addSubview(omnibox.suggestions)
        addSubview(findBar)
        addSubview(downloadsPanel)
        addSubview(observationPanel)
        addSubview(tabStrip)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var acceptsFirstResponder: Bool { true }

    /// 顯示／收起用量面板。
    ///
    /// 面板出現時**把內容區推窄**（不是蓋在上面）。這是刻意的：蓋上去會令
    /// 頁面右邊永遠看不到，而用量面板最不應該做的就是令人看不見東西。
    /// 代價是 CEF 會收到 `WasResized` 並重新排版頁面 —— 這正是我們要的
    /// （頁面應該真的變窄）。
    func setObservationPanelVisible(_ visible: Bool) {
        guard observationPanel.isHidden == visible else { return }
        observationPanel.isHidden = !visible
        needsLayout = true
        // 立刻排版：使用者按 ⌘⇧E 之後不應該看到「等下一輪 run loop 才動」。
        layoutSubtreeIfNeeded()
    }

    var isObservationPanelVisible: Bool { !observationPanel.isHidden }

    /// 顯示／收起下載面板。與用量面板相反：**不重排內容區**。
    func setDownloadsPanelVisible(_ visible: Bool) {
        guard downloadsPanel.isHidden == visible else { return }
        downloadsPanel.isHidden = !visible
    }

    var isDownloadsPanelVisible: Bool { !downloadsPanel.isHidden }

    override func layout() {
        super.layout()

        let topInset = titlebarHeight
        let stripHeight = TabStripView.height
        let contentHeight = max(bounds.height - topInset - stripHeight, 0)
        let panelWidth = observationPanel.isHidden ? 0 : ObservationPanelView.width
        let contentWidth = max(bounds.width - panelWidth, 0)

        tabStrip.frame = NSRect(
            x: 0,
            y: bounds.height - topInset - stripHeight,
            width: bounds.width,
            height: stripHeight
        )
        contentContainer.frame = NSRect(
            x: 0,
            y: 0,
            width: contentWidth,
            height: contentHeight
        )
        observationPanel.frame = NSRect(
            x: contentWidth,
            y: 0,
            width: panelWidth,
            height: contentHeight
        )

        // 網址欄貼在內容區上緣，左右留邊。它是浮層，不改變 contentContainer 的
        // 尺寸 —— 改變尺寸會令 CEF 收到 WasResized 並重新 layout 頁面。
        // 面板開著的時候網址欄也要縮，否則它會壓在面板上面。
        omnibox.frame = NSRect(
            x: OmniboxView.horizontalInset,
            y: contentHeight - OmniboxView.height - OmniboxView.topInset,
            width: max(contentWidth - OmniboxView.horizontalInset * 2, 0),
            height: OmniboxView.height
        )

        // 歷史候補貼在網址欄正下方，同寬。同樣是浮層（不動 contentContainer）。
        let suggestionsHeight = min(omnibox.suggestions.preferredHeight,
                                    max(omnibox.frame.minY - OmniboxSuggestionsView.gap, 0))
        omnibox.suggestions.frame = NSRect(
            x: omnibox.frame.minX,
            y: omnibox.frame.minY - OmniboxSuggestionsView.gap - suggestionsHeight,
            width: omnibox.frame.width,
            height: suggestionsHeight
        )

        // find bar 靠右上。與網址欄同一條水平線，但兩者寬度加起來仍然
        // 不會重疊（視窗最小 640，網址欄是「填滿剩餘寬度」的那一個）。
        findBar.frame = NSRect(
            x: max(contentWidth - FindBarView.width - FindBarView.trailingInset, 0),
            y: contentHeight - FindBarView.height - FindBarView.topInset,
            width: min(FindBarView.width, contentWidth),
            height: FindBarView.height
        )

        // 下載面板貼右下角。夾在 `max(…, 0)` 之內：視窗比面板窄的時候
        // frame 仍然要有效（負寬度會令 layer 完全消失，而不是「擠一擠」）。
        downloadsPanel.frame = NSRect(
            x: max(contentWidth - DownloadsPanelView.width - DownloadsPanelView.inset, 0),
            y: DownloadsPanelView.inset,
            width: min(DownloadsPanelView.width, contentWidth),
            height: min(DownloadsPanelView.height, max(contentHeight - 24, 0))
        )
    }
}
