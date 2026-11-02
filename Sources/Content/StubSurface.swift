import AppKit

/// M0 的假內容層：不做任何渲染，只顯示自己的編號與 URL。
///
/// 編號是「切換 tab 時 view 有沒有被重建」的可視證據 —— 如果切換後編號變了，
/// 代表 `ContentContainerView` 把 view 殺掉重建，狀態保留就破了。
@MainActor
public final class StubSurface: NSView, ContentSurface {

    public weak var delegate: (any ContentSurfaceDelegate)?
    public private(set) var currentURL: URL?

    public var view: NSView { self }
    public var canGoBack: Bool { false }
    public var canGoForward: Bool { false }
    public var title: String? { currentURL?.host() ?? "新分頁" }

    private let index: Int
    private let indexLabel = NSTextField(labelWithString: "")
    private let urlLabel = NSTextField(labelWithString: "about:blank")
    private let hintLabel = NSTextField(labelWithString: "M0 · 內容層未接上（M1 會換成 Chromium）")

    public init(index: Int = 0) {
        self.index = index
        super.init(frame: .zero)
        setUpSubviews()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    private func setUpSubviews() {
        indexLabel.translatesAutoresizingMaskIntoConstraints = false
        indexLabel.stringValue = "分頁 #\(index)"
        indexLabel.font = .systemFont(ofSize: 15, weight: .medium)
        indexLabel.textColor = .labelColor
        indexLabel.alignment = .center

        urlLabel.translatesAutoresizingMaskIntoConstraints = false
        urlLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        urlLabel.textColor = .secondaryLabelColor
        urlLabel.alignment = .center
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.maximumNumberOfLines = 1

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = .systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alignment = .center

        addSubview(indexLabel)
        addSubview(urlLabel)
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            indexLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            indexLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -18),
            indexLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            indexLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            urlLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            urlLabel.topAnchor.constraint(equalTo: indexLabel.bottomAnchor, constant: 6),
            urlLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            urlLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            hintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: urlLabel.bottomAnchor, constant: 14)
        ])
    }

    /// 畫成頁面底色，令內容區同殼層的灰色分得開。
    public override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    public func load(_ url: URL) {
        currentURL = url
        urlLabel.stringValue = url.absoluteString
        delegate?.surfaceDidStartLoading(self)
        delegate?.surfaceDidUpdateURL(self)
        delegate?.surfaceDidUpdateTitle(self)
        delegate?.surfaceDidFinishLoading(self)
    }

    public func stopLoading() {}

    public func reload() {
        if let currentURL { load(currentURL) }
    }

    public func goBack() {}
    public func goForward() {}
}
