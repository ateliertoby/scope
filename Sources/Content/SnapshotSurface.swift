import AppKit

/// 有 snapshot 的休眠分頁。
/// 只持有讀圖的閉包，不長期持有解碼後的點陣圖（每張約 14MB）：進入視窗才解碼，離開就放掉。
@MainActor
public final class SnapshotSurface: NSView, DormantSurface {

    public weak var delegate: (any ContentSurfaceDelegate)?
    public private(set) var currentURL: URL?
    public let hibernatedState: HibernatedState?

    public var view: NSView { self }
    public var canGoBack: Bool { false }
    public var canGoForward: Bool { false }
    public var title: String? { hibernatedState?.title ?? currentURL?.host() }

    /// 由殼層注入（`SnapshotStore.read`），Content 不知道快照存在哪裡。
    private let imageProvider: () -> CGImage?

    private let imageView = NSImageView()
    private let scrim = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let urlLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "休眠中 · 切換到這個分頁時才會載入")

    /// `nil` = 未解碼或者已放掉。
    private var decoded: CGImage?

    /// 診斷用：解碼與放掉的次數。
    public private(set) var debugDecodeCount = 0
    public private(set) var debugReleaseCount = 0

    public var debugImageLoaded: Bool { decoded != nil }

    public init(state: HibernatedState, imageProvider: @escaping () -> CGImage?) {
        self.hibernatedState = state
        self.imageProvider = imageProvider
        self.currentURL = state.url
        super.init(frame: .zero)
        wantsLayer = true
        setUpSubviews()
        refreshLabels()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    private func setUpSubviews() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        // 圖未解碼時的底色。
        imageView.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor

        scrim.translatesAutoresizingMaskIntoConstraints = false
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        urlLabel.translatesAutoresizingMaskIntoConstraints = false
        urlLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        urlLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.maximumNumberOfLines = 1

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .white
        hintLabel.alignment = .right

        addSubview(imageView)
        addSubview(scrim)
        scrim.addSubview(titleLabel)
        scrim.addSubview(urlLabel)
        scrim.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),

            scrim.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrim.heightAnchor.constraint(equalToConstant: 52),

            titleLabel.leadingAnchor.constraint(equalTo: scrim.leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: scrim.topAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            urlLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            urlLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            urlLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            hintLabel.trailingAnchor.constraint(equalTo: scrim.trailingAnchor, constant: -16),
            hintLabel.centerYAnchor.constraint(equalTo: scrim.centerYAnchor)
        ])
    }

    private func refreshLabels() {
        titleLabel.stringValue = hibernatedState?.title ?? "（未命名）"
        urlLabel.stringValue = currentURL?.absoluteString ?? ""
    }

    // MARK: - 解碼的生命週期

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            releaseImage()
        } else {
            loadImageIfNeeded()
        }
    }

    private func loadImageIfNeeded() {
        guard decoded == nil else { return }
        guard let image = imageProvider() else {
            NSLog("[scope] snapshot：讀不到圖，退回文字（%@）", hibernatedState?.snapshotName ?? "nil")
            return
        }
        decoded = image
        debugDecodeCount += 1
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private func releaseImage() {
        guard decoded != nil else { return }
        decoded = nil
        debugReleaseCount += 1
        imageView.image = nil
    }

    public override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    // MARK: - ContentSurface

    /// 只更新顯示，**不會**載入（同 `HibernatedSurface`）。
    public func load(_ url: URL) {
        guard url != currentURL else { return }
        currentURL = url
        refreshLabels()
    }

    public func stopLoading() {}
    public func reload() {}
    public func goBack() {}
    public func goForward() {}
}
