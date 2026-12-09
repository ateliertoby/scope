import AppKit
import Browser

/// 導覽工具列：tab strip 正下方的一條固定列（上一頁／下一頁／重新載入、網址欄、
/// 批註模式、用量面板）。
///
/// 它**佔佈局空間**（內容區由它下緣開始），所以只在視窗尺寸改變時才令 CEF
/// 收到 `WasResized` —— 網址欄的聚焦／收起不會再動到內容區。
///
/// 與 `BrowserRootView`／`TabStripView` 一樣用明確 frame，不用 Auto Layout。
@MainActor
final class NavigationToolbarView: NSView, NSMenuDelegate {

    static let height: CGFloat = 38

    private struct Metrics {
        static let omniboxHeight: CGFloat = 28
        /// 比這窄就用 `compact`（手機視口的視窗寬 360–412）。
        static let compactWidth: CGFloat = 480
        /// 比這窄連「下一頁」也收起（⌘] 與選單仍然有效）。
        static let hideForwardWidth: CGFloat = 400

        let buttonSize: NSSize
        let edgeInset: CGFloat
        let buttonGap: CGFloat
        /// 按鈕群與網址欄之間的距離。
        let omniboxGap: CGFloat

        static let regular = Metrics(buttonSize: NSSize(width: 28, height: 26),
                                     edgeInset: 8, buttonGap: 2, omniboxGap: 8)
        static let compact = Metrics(buttonSize: NSSize(width: 24, height: 26),
                                     edgeInset: 4, buttonGap: 1, omniboxGap: 4)
    }

    let omnibox: OmniboxView

    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onReloadOrStop: (() -> Void)?
    var onTogglePinMode: (() -> Void)?
    var onToggleObservationPanel: (() -> Void)?
    /// M5 M1：Handover（交給 Agent）／Takeover（拿回來）。
    var onToggleAutopilot: (() -> Void)?

    /// M6 M1：桌面 ↔ 手機視口，以及右鍵選單的機型／旋轉。
    var onToggleViewport: (() -> Void)?
    var onSelectViewportPreset: ((ViewportProfile) -> Void)?
    var onToggleViewportLandscape: (() -> Void)?
    /// M7 M1：錯誤徽章 → 這個分頁的原生 DevTools。
    var onOpenDevTools: (() -> Void)?

    static let viewportToolTip = "切換手機視口（⌥⌘M）— 右鍵選擇機型"
    static let handoverToolTip = "交給 Agent 駕駛（Handover）"
    static let takeoverToolTip = "Agent 駕駛中 — 點擊或按 Esc 接管（Takeover）"
    static let fsdToolTip = "FSD 全自動中 — 連按兩下此掣或連按兩下 Esc 接管"
    static let fsdArmedToolTip = "再按一次即可接管控制權（Takeover）"

    private let backButton = ToolbarIconButton(symbol: "chevron.left", label: "上一頁", toolTip: "上一頁（⌘[）")
    private let forwardButton = ToolbarIconButton(symbol: "chevron.right", label: "下一頁", toolTip: "下一頁（⌘]）")
    private let reloadButton = ToolbarIconButton(symbol: "arrow.clockwise", label: "重新載入", toolTip: "重新載入（⌘R）")
    private let pinButton = ToolbarIconButton(symbol: "mappin.and.ellipse", label: "批註模式", toolTip: "批註模式（⌥⇧I）")
    private let usageButton = ToolbarIconButton(symbol: "gauge.with.dots.needle.33percent",
                                                label: "用量面板", toolTip: "用量面板（⌘⇧E）")
    /// `steeringwheel` 要 macOS 13 的 SF Symbols；沒有就用 `cpu`。
    private static let driveSymbol = firstAvailableSymbol("steeringwheel", fallback: "cpu")
    private static let fsdSymbol = firstAvailableSymbol("lock.shield", fallback: driveSymbol)

    private static func firstAvailableSymbol(_ name: String, fallback: String) -> String {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil ? name : fallback
    }

    private let controlButton = ToolbarIconButton(
        symbol: NavigationToolbarView.driveSymbol,
        label: "Agent 駕駛", toolTip: NavigationToolbarView.handoverToolTip)
    /// 按鈕現在畫的是 FSD 圖示。
    private var showsFSDSymbol = false
    private let viewportButton = ToolbarIconButton(symbol: "iphone", label: "手機檢視",
                                                   toolTip: NavigationToolbarView.viewportToolTip)
    /// M7 M1：`⚠ N`。沒有錯誤時隱藏而且不佔位置。
    private let errorPill = ErrorPillButton()
    private let separator = NSView()
    private var viewport: ViewportProfile = .desktop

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
            (viewportButton, #selector(viewportTapped)),
        ] {
            button.target = self
            button.action = action
            addSubview(button)
        }
        // 有 `menu` 的 view，右鍵由 AppKit 自動彈出；內容在打開之前才重建。
        errorPill.target = self
        errorPill.action = #selector(errorPillTapped)
        errorPill.isHidden = true
        addSubview(errorPill)
        let viewportMenu = NSMenu()
        viewportMenu.delegate = self
        viewportButton.menu = viewportMenu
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
                isPinModeActive: Bool, isObservationVisible: Bool, control: TabControl = .manual,
                fsdTakeoverArmed: Bool = false, viewport: ViewportProfile = .desktop,
                errorCount: Int = 0) {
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
        updateControlButton(control, fsdTakeoverArmed: fsdTakeoverArmed)
        self.viewport = viewport
        viewportButton.isActive = !viewport.isDesktop
        viewportButton.toolTip = viewport.isDesktop
            ? Self.viewportToolTip
            : "手機視口：\(viewport.label) — 點擊切回桌面（⌥⌘M），右鍵選擇機型"
        setErrorCount(errorCount)
    }

    /// 只更新錯誤徽章（CDP 事件很頻繁，不必每次都重刷整條工具列）。
    func setErrorCount(_ count: Int) {
        let label = count > 0 ? Self.errorPillLabel(count) : ""
        let hidden = count <= 0
        guard hidden != errorPill.isHidden || label != errorPill.label else { return }
        errorPill.isHidden = hidden
        errorPill.label = label
        errorPill.toolTip = hidden ? nil : "頁面有 \(count) 個錯誤 — 點擊打開 DevTools（⌥⌘I）"
        needsLayout = true
    }

    /// `2`、`99`、`99+`。
    static func errorPillLabel(_ count: Int) -> String {
        count > 99 ? "99+" : String(count)
    }

    /// 診斷／測試用：錯誤徽章現在的狀態。
    var debugErrorPillState: (isHidden: Bool, label: String, toolTip: String?, width: CGFloat) {
        (errorPill.isHidden, errorPill.label, errorPill.toolTip, errorPill.frame.width)
    }

    /// 測試用：按一下錯誤徽章（走真的 target／action）。
    func debugClickErrorPill() {
        errorPill.sendAction(errorPill.action, to: errorPill.target)
    }

    private func updateControlButton(_ control: TabControl, fsdTakeoverArmed: Bool) {
        let isFSD = control == .fsd
        if isFSD != showsFSDSymbol {
            showsFSDSymbol = isFSD
            controlButton.setSymbol(isFSD ? Self.fsdSymbol : Self.driveSymbol,
                                    label: isFSD ? "FSD 全自動駕駛" : "Agent 駕駛")
        }
        controlButton.isActive = control.isAgentControlled
        switch control {
        case .manual:
            controlButton.activeTintColor = .controlAccentColor
            controlButton.toolTip = Self.handoverToolTip
        case .autopilot:
            controlButton.activeTintColor = .controlAccentColor
            controlButton.toolTip = Self.takeoverToolTip
        case .fsd:
            controlButton.activeTintColor = fsdTakeoverArmed ? .systemOrange : .systemPurple
            controlButton.toolTip = fsdTakeoverArmed ? Self.fsdArmedToolTip : Self.fsdToolTip
        }
    }

    /// 診斷／測試用：切換鈕現在的狀態。
    var debugAutopilotButtonState: (isActive: Bool, toolTip: String?, tint: NSColor?) {
        (controlButton.isActive, controlButton.toolTip, controlButton.contentTintColor)
    }

    /// 測試用：按一下切換鈕（走真的 target／action）。
    func debugClickAutopilotButton() {
        controlButton.sendAction(controlButton.action, to: controlButton.target)
    }

    /// 診斷／測試用：視口按鈕現在的狀態。
    var debugViewportButtonState: (isActive: Bool, toolTip: String?) {
        (viewportButton.isActive, viewportButton.toolTip)
    }

    // MARK: - 視口選單

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        for preset in ViewportPreset.allCases where preset != .custom {
            let item = NSMenuItem(title: preset == .desktop ? "桌面版" : preset.displayName,
                                  action: #selector(viewportPresetChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = preset == viewport.preset ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let rotate = NSMenuItem(title: viewport.isLandscape ? "旋轉為直向" : "旋轉為橫向",
                                action: #selector(viewportRotateChosen), keyEquivalent: "")
        rotate.target = self
        rotate.isEnabled = !viewport.isDesktop
        menu.addItem(rotate)
    }

    @objc private func viewportPresetChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = ViewportPreset(rawValue: raw) else { return }
        // 換機型保留目前的方向。
        onSelectViewportPreset?(.preset(preset, landscape: viewport.isLandscape))
    }

    @objc private func viewportRotateChosen() { onToggleViewportLandscape?() }

    override func layout() {
        super.layout()
        let metrics = bounds.width < Metrics.compactWidth ? Metrics.compact : Metrics.regular
        let size = metrics.buttonSize
        forwardButton.isHidden = bounds.width < Metrics.hideForwardWidth
        let buttonY = ((bounds.height - size.height) / 2).rounded()

        var x = metrics.edgeInset
        for button in [backButton, forwardButton, reloadButton] where !button.isHidden {
            button.frame = NSRect(x: x, y: buttonY, width: size.width, height: size.height)
            x += size.width + metrics.buttonGap
        }
        let omniboxMinX = x - metrics.buttonGap + metrics.omniboxGap

        var right = bounds.width - metrics.edgeInset
        for button in [usageButton, pinButton, controlButton, viewportButton] {
            right -= size.width
            button.frame = NSRect(x: right, y: buttonY, width: size.width, height: size.height)
            right -= metrics.buttonGap
        }
        if !errorPill.isHidden {
            let width = errorPill.intrinsicContentSize.width
            right -= width
            errorPill.frame = NSRect(x: right, y: buttonY, width: width, height: size.height)
            right -= metrics.buttonGap
        }
        let omniboxMaxX = right + metrics.buttonGap - metrics.omniboxGap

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
    @objc private func viewportTapped() { onToggleViewport?() }
    @objc private func errorPillTapped() { onOpenDevTools?() }
}

/// 工具列的錯誤徽章：紅色三角形 + 數字，淡紅底的膠囊。
@MainActor
private final class ErrorPillButton: NSButton {

    var label = "" {
        didSet {
            guard label != oldValue else { return }
            attributedTitle = NSAttributedString(string: label, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.systemRed,
            ])
            setAccessibilityLabel("頁面錯誤 \(label)")
            invalidateIntrinsicContentSize()
        }
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "錯誤")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        contentTintColor = .systemRed
        wantsLayer = true
        layer?.cornerRadius = 6
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 10, height: base.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.12).cgColor
        }
    }
}

/// 工具列的圖示按鈕：無邊框，滑過時有淡底色，`isActive` 時用 `activeTintColor`。
@MainActor
private final class ToolbarIconButton: NSButton {

    var isActive = false {
        didSet { if isActive != oldValue { applyStyle() } }
    }

    /// `isActive` 時的顏色。
    var activeTintColor: NSColor = .controlAccentColor {
        didSet { if activeTintColor != oldValue { applyStyle() } }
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
                background = activeTintColor.withAlphaComponent(isHighlighted ? 0.28 : 0.18)
            } else if isEnabled && isHighlighted {
                background = NSColor.labelColor.withAlphaComponent(0.12)
            } else if isEnabled && isHovering {
                background = NSColor.labelColor.withAlphaComponent(0.06)
            } else {
                background = .clear
            }
            layer?.backgroundColor = background.cgColor
        }
        contentTintColor = isActive ? activeTintColor
            : (isEnabled ? .secondaryLabelColor : .tertiaryLabelColor)
    }
}
