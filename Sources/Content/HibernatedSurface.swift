import AppKit

/// 沒有 snapshot 的休眠分頁：沒有 renderer、網絡請求或計時器。
/// 顯示前通常已換成真引擎；這個 view 是 hydrate 失敗時的後備畫面。
@MainActor
public final class HibernatedSurface: NSView, DormantSurface {

    public weak var delegate: (any ContentSurfaceDelegate)?
    public private(set) var currentURL: URL?

    /// `nil` 代表從未真正休眠過（例如由會話恢復的分頁）。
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

    /// 只更新顯示，**不會**觸發載入，也不發出 delegate 事件。要載入必須先換成真引擎（`TabStore.replaceSurface`）。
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
