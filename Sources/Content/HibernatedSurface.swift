import AppKit

/// 休眠分頁的內容層。
///
/// 恢復會話時（SPEC §8.2）只有 active 分頁真的載入，其餘停在這裡：
/// 沒有 renderer、沒有網絡請求、沒有計時器，只有三個標籤。
///
/// **它幾乎不會被看到**：殼層在把分頁顯示出來之前就會先 hydrate（換成
/// 真的 `CEFSurface`），所以使用者見到的是頁面本身。這個 view 存在的理由
/// 是「hydrate 失敗時不要留下一片空白」—— 一片空白與「載入中」在畫面上
/// 無法區分，而兩者要查的地方完全不同。
@MainActor
public final class HibernatedSurface: NSView, DormantSurface {

    public weak var delegate: (any ContentSurfaceDelegate)?
    public private(set) var currentURL: URL?

    /// 休眠時記下的狀態。
    ///
    /// **可以係 nil**：會話恢復（C4）與「冇 snapshot 的降級路徑」都會用
    /// `init(url:title:)` 建立它，那時沒有任何休眠狀態可言 —— 它不是「休眠了」，
    /// 而是「啟動時就沒有載入」。
    public let hibernatedState: HibernatedState?

    public var view: NSView { self }
    public var canGoBack: Bool { false }
    public var canGoForward: Bool { false }
    public var title: String? { storedTitle.isEmpty ? currentURL?.host() : storedTitle }

    private var storedTitle: String
    private let titleLabel = NSTextField(labelWithString: "")
    private let urlLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "休眠中 · 切換到這個分頁時才會載入")

    public init(url: URL, title: String, state: HibernatedState? = nil) {
        self.currentURL = url
        self.storedTitle = title
        self.hibernatedState = state
        super.init(frame: .zero)
        wantsLayer = true
        setUpSubviews()
        refreshLabels()
    }

    /// 由休眠狀態建立。C3 的 coordinator 走這一條（冇圖的降級路徑）。
    public convenience init(state: HibernatedState) {
        self.init(url: state.url, title: state.title, state: state)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    private func setUpSubviews() {
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2

        urlLabel.translatesAutoresizingMaskIntoConstraints = false
        urlLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        urlLabel.textColor = .secondaryLabelColor
        urlLabel.alignment = .center
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.maximumNumberOfLines = 1

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.alignment = .center

        addSubview(titleLabel)
        addSubview(urlLabel)
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            urlLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            urlLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            urlLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            urlLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            hintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: urlLabel.bottomAnchor, constant: 14)
        ])
    }

    private func refreshLabels() {
        titleLabel.stringValue = title ?? "（未命名）"
        urlLabel.stringValue = currentURL?.absoluteString ?? ""
    }

    public override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    /// 對休眠分頁呼叫 `load` 只會更新顯示，**不會**觸發載入。
    ///
    /// 真正要載入的人要先把它換成真引擎（`TabStore.replaceSurface`）。
    /// 若這裡偷偷叫 delegate 假裝開始載入，就會出現「標題轉圈但永遠不動」——
    /// 比誠實地顯示「休眠中」更差。
    public func load(_ url: URL) {
        guard url != currentURL else { return }
        currentURL = url
        storedTitle = ""
        refreshLabels()
    }

    public func stopLoading() {}
    public func reload() {}
    public func goBack() {}
    public func goForward() {}
}
