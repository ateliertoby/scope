import AppKit

/// 視窗的根 view：只負責佈局。
///
/// **選單動作不可以放在這裡**，要放在 `NSWindowController`：first responder 變成 `NSWindow` 本身時
/// （例如關掉分頁之後），responder chain 會跳過 contentView，⌘T／⌘W 就沒有反應。
///
/// 佈局在 `layout()` 用明確 frame 計算，不用 Auto Layout。
@MainActor
final class BrowserRootView: NSView {

    let tabStrip = TabStripView()
    let contentContainer = ContentContainerView()
    let omnibox = OmniboxView()
    let toolbar: NavigationToolbarView
    let findBar = FindBarView()

    /// 資料由 `ObservationFeed` 注入。
    let observationStore = ObservationPanelStore()
    let observationPanel: ObservationPanelView

    /// 右下浮層，不佔佈局空間。
    let downloadsStore = DownloadsPanelStore()
    let downloadsPanel: DownloadsPanelView

    /// 全尺寸內容視窗下，內容區從這裡開始向下。
    private var titlebarHeight: CGFloat {
        guard let window else { return 28 }
        return max(window.frame.height - window.contentLayoutRect.height, 0)
    }

    override init(frame frameRect: NSRect) {
        self.observationPanel = ObservationPanelView(store: observationStore)
        self.downloadsPanel = DownloadsPanelView(store: downloadsStore)
        self.toolbar = NavigationToolbarView(omnibox: omnibox)
        super.init(frame: frameRect)
        wantsLayer = true
        // z-order 不能亂：strip 一定要在內容區之後加入，否則可能被合成漏掉而不可見（見 `TabStripView`）。
        // 候補清單會蓋到內容區與用量面板，所以放最上層。
        addSubview(contentContainer)
        addSubview(findBar)
        addSubview(downloadsPanel)
        addSubview(observationPanel)
        addSubview(toolbar)
        addSubview(tabStrip)
        addSubview(omnibox.suggestions)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var acceptsFirstResponder: Bool { true }

    /// **把內容區推窄**而不是蓋在上面；CEF 會收到 `WasResized` 並重新排版。
    func setObservationPanelVisible(_ visible: Bool) {
        guard observationPanel.isHidden == visible else { return }
        observationPanel.isHidden = !visible
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    var isObservationPanelVisible: Bool { !observationPanel.isHidden }

    /// 與用量面板相反：**不重排內容區**。
    func setDownloadsPanelVisible(_ visible: Bool) {
        guard downloadsPanel.isHidden == visible else { return }
        downloadsPanel.isHidden = !visible
    }

    var isDownloadsPanelVisible: Bool { !downloadsPanel.isHidden }

    override func layout() {
        super.layout()

        let topInset = titlebarHeight
        let stripHeight = TabStripView.height
        let toolbarHeight = NavigationToolbarView.height
        let contentHeight = max(bounds.height - topInset - stripHeight - toolbarHeight, 0)
        let panelWidth = observationPanel.isHidden ? 0 : ObservationPanelView.width
        let contentWidth = max(bounds.width - panelWidth, 0)

        tabStrip.frame = NSRect(
            x: 0,
            y: bounds.height - topInset - stripHeight,
            width: bounds.width,
            height: stripHeight
        )
        toolbar.frame = NSRect(
            x: 0,
            y: bounds.height - topInset - stripHeight - toolbarHeight,
            width: bounds.width,
            height: toolbarHeight
        )
        // 先排工具列，下面才換算得到網址欄在根 view 的位置。
        toolbar.layoutSubtreeIfNeeded()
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

        // 貼在網址欄正下方。不改 contentContainer 的尺寸，否則 CEF 會重新 layout 頁面。
        let omniboxInRoot = toolbar.convert(omnibox.frame, to: self)
        let suggestionsHeight = min(omnibox.suggestions.preferredHeight,
                                    max(omniboxInRoot.minY - OmniboxSuggestionsView.gap, 0))
        omnibox.suggestions.frame = NSRect(
            x: omniboxInRoot.minX,
            y: omniboxInRoot.minY - OmniboxSuggestionsView.gap - suggestionsHeight,
            width: omniboxInRoot.width,
            height: suggestionsHeight
        )

        findBar.frame = NSRect(
            x: max(contentWidth - FindBarView.width - FindBarView.trailingInset, 0),
            y: contentHeight - FindBarView.height - FindBarView.topInset,
            width: min(FindBarView.width, contentWidth),
            height: FindBarView.height
        )

        // 夾在 0 以上：負寬度會令 layer 完全消失。
        downloadsPanel.frame = NSRect(
            x: max(contentWidth - DownloadsPanelView.width - DownloadsPanelView.inset, 0),
            y: DownloadsPanelView.inset,
            width: min(DownloadsPanelView.width, contentWidth),
            height: min(DownloadsPanelView.height, max(contentHeight - 24, 0))
        )
    }
}
