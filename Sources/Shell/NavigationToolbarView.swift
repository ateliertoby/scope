import AppKit

/// 導覽工具列：tab strip 正下方的一條固定列（上一頁／下一頁／重新載入、網址欄、
/// 批註模式、用量面板）。
///
/// 它**佔佈局空間**（內容區由它下緣開始），所以只在視窗尺寸改變時才令 CEF
/// 收到 `WasResized` —— 網址欄的聚焦／收起不會再動到內容區。
///
/// 與 `BrowserRootView`／`TabStripView` 一樣用明確 frame，不用 Auto Layout。
@MainActor
final class NavigationToolbarView: NSView {

    static let height: CGFloat = 38

    private enum Metrics {
        static let buttonSize = NSSize(width: 28, height: 26)
        static let edgeInset: CGFloat = 8
        static let buttonGap: CGFloat = 2
        /// 按鈕群與網址欄之間的距離。
        static let omniboxGap: CGFloat = 8
        static let omniboxHeight: CGFloat = 28
    }

    let omnibox: OmniboxView

    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onReloadOrStop: (() -> Void)?
    var onTogglePinMode: (() -> Void)?
    var onToggleObservationPanel: (() -> Void)?
    /// M5 M1：Handover（交給 Agent）／Takeover（拿回來）。
    var onToggleAutopilot: (() -> Void)?

    static let handoverToolTip = "交給 Agent 駕駛（Handover）"
    static let takeoverToolTip = "Agent 駕駛中 — 點擊或按 Esc 接管（Takeover）"

    private let backButton = ToolbarIconButton(symbol: "chevron.left", label: "上一頁", toolTip: "上一頁（⌘[）")
    private let forwardButton = ToolbarIconButton(symbol: "chevron.right", label: "下一頁", toolTip: "下一頁（⌘]）")
    private let reloadButton = ToolbarIconButton(symbol: "arrow.clockwise", label: "重新載入", toolTip: "重新載入（⌘R）")
    private let pinButton = ToolbarIconButton(symbol: "mappin.and.ellipse", label: "批註模式", toolTip: "批註模式（⌥⇧I）")
    private let usageButton = ToolbarIconButton(symbol: "gauge.with.dots.needle.33percent",
                                                label: "用量面板", toolTip: "用量面板（⌘⇧E）")
    /// `steeringwheel` 要 macOS 13 的 SF Symbols；沒有就用 `cpu`。
    private let controlButton = ToolbarIconButton(
        symbol: NSImage(systemSymbolName: "steeringwheel", accessibilityDescription: nil) != nil
            ? "steeringwheel" : "cpu",
        label: "Agent 駕駛", toolTip: NavigationToolbarView.handoverToolTip)
    private let separator = NSView()

    private var isLoading = false

    init(omnibox: OmniboxView) {
        self.omnibox = omnibox
        super.init(frame: .zero)
        wantsLayer = true
        separator.wantsLayer = true

        for (button, action) in [
            (backButton, #selector(backTapped)),
            (forwardButton, #selector(forwardTapped)),
            (reloadButton, #selector(reloadTapped)),
            (pinButton, #selector(pinTapped)),
            (usageButton, #selector(usageTapped)),
            (controlButton, #selector(controlTapped)),
        ] {
            button.target = self
            button.action = action
            addSubview(button)
        }
        addSubview(omnibox)
        addSubview(separator)
        updateColors()
        update(canGoBack: false, canGoForward: false, isLoading: false,
               isPinModeActive: false, isObservationVisible: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    /// 同步按鈕狀態。殼層每次分頁／載入／面板狀態變了就呼叫一次（冪等）。
    func update(canGoBack: Bool, canGoForward: Bool, isLoading: Bool,
                isPinModeActive: Bool, isObservationVisible: Bool, isAutopilot: Bool = false) {
        backButton.isEnabled = canGoBack
        forwardButton.isEnabled = canGoForward
        if isLoading != self.isLoading || reloadButton.image == nil {
            self.isLoading = isLoading
            reloadButton.setSymbol(isLoading ? "xmark" : "arrow.clockwise",
                                   label: isLoading ? "停止載入" : "重新載入")
            reloadButton.toolTip = isLoading ? "停止載入" : "重新載入（⌘R）"
        }
        pinButton.isActive = isPinModeActive
        usageButton.isActive = isObservationVisible
        controlButton.isActive = isAutopilot
        controlButton.toolTip = isAutopilot ? Self.takeoverToolTip : Self.handoverToolTip
    }

    /// 診斷／測試用：切換鈕現在的狀態。
    var debugAutopilotButtonState: (isActive: Bool, toolTip: String?) {
        (controlButton.isActive, controlButton.toolTip)
    }

    override func layout() {
        super.layout()
        let size = Metrics.buttonSize
        let buttonY = ((bounds.height - size.height) / 2).rounded()

        var x = Metrics.edgeInset
        for button in [backButton, forwardButton, reloadButton] {
            button.frame = NSRect(x: x, y: buttonY, width: size.width, height: size.height)
            x += size.width + Metrics.buttonGap
        }
        let omniboxMinX = x - Metrics.buttonGap + Metrics.omniboxGap

        var right = bounds.width - Metrics.edgeInset
        for button in [usageButton, pinButton, controlButton] {
            right -= size.width
            button.frame = NSRect(x: right, y: buttonY, width: size.width, height: size.height)
            right -= Metrics.buttonGap
        }
        let omniboxMaxX = right + Metrics.buttonGap - Metrics.omniboxGap

        omnibox.frame = NSRect(
            x: omniboxMinX,
            y: ((bounds.height - Metrics.omniboxHeight) / 2).rounded(),
            width: max(omniboxMaxX - omniboxMinX, 0),
            height: Metrics.omniboxHeight
        )
        separator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        // layer 顏色不跟外觀自動更新（同 TabStripView）。
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }

    @objc private func backTapped() { onBack?() }
    @objc private func forwardTapped() { onForward?() }
    @objc private func reloadTapped() { onReloadOrStop?() }
    @objc private func pinTapped() { onTogglePinMode?() }
    @objc private func usageTapped() { onToggleObservationPanel?() }
    @objc private func controlTapped() { onToggleAutopilot?() }
}

/// 工具列的圖示按鈕：無邊框，滑過時有淡底色，`isActive` 時用強調色。
@MainActor
private final class ToolbarIconButton: NSButton {

    var isActive = false {
        didSet { if isActive != oldValue { applyStyle() } }
    }

    private var isHovering = false
    private var hoverArea: NSTrackingArea?

    init(symbol: String, label: String, toolTip: String) {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        title = ""
        wantsLayer = true
        layer?.cornerRadius = 6
        self.toolTip = toolTip
        setSymbol(symbol, label: label)
        applyStyle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    func setSymbol(_ name: String, label: String) {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
        setAccessibilityLabel(label)
    }

    override var isEnabled: Bool {
        didSet { applyStyle() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        applyStyle()
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyStyle()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let background: NSColor
            if isActive {
                background = NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.28 : 0.18)
            } else if isEnabled && isHighlighted {
                background = NSColor.labelColor.withAlphaComponent(0.12)
            } else if isEnabled && isHovering {
                background = NSColor.labelColor.withAlphaComponent(0.06)
            } else {
                background = .clear
            }
            layer?.backgroundColor = background.cgColor
        }
        contentTintColor = isActive ? .controlAccentColor
            : (isEnabled ? .secondaryLabelColor : .tertiaryLabelColor)
    }
}
