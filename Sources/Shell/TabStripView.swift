import AppKit
import Browser

extension NSPasteboard.PasteboardType {
    static let scopeTab = NSPasteboard.PasteboardType("app.scope.tab")
}

/// tab strip。**一定要在 `ContentContainerView` 之後加入**（位於上層）：
/// 與 layer-backed 的同層視圖混用時，z-order 不對會令整條 strip 不顯示，而 frame 與 layer 看起來都正確。
@MainActor
final class TabStripView: NSView {

    static let height: CGFloat = 36

    /// 參數為 (tab id, 目標索引)。
    var onMove: ((UUID, Int) -> Void)?
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onNewTab: (() -> Void)?

    /// 由別的 app 拖進來的網址／檔案。
    var onOpenDroppedURLs: (([URL]) -> Void)?

    /// 分頁被拖出所有視窗之後放手；要不要開新視窗由殼層決定。
    var onDragOutTab: ((UUID, NSPoint) -> Void)?

    /// 診斷用：最近一次外部拖放被拒絕的原因。
    private(set) var lastDropRejection: String?

    private var tabs: [TabModel] = []
    private var activeID: UUID?
    private var hoverID: UUID?

    private var pills: [UUID: NSView] = [:]
    private var labels: [UUID: NSTextField] = [:]
    private var closers: [UUID: NSButton] = [:]
    /// Agent 駕駛中的分頁標題前的小圓點。
    private var autopilotDots: [UUID: NSView] = [:]
    private var computedFrames: [UUID: NSRect] = [:]

    private let newTabButton = NSButton()
    private let indicator = NSView()
    private var trackingAreaRef: NSTrackingArea?

    private var pendingDragID: UUID?
    /// 已經開始拖的分頁（`pendingDragID` 是按下了、還未拖）。
    private var activeDragID: UUID?
    private var dragStartPoint: NSPoint?
    private var currentInsertionIndex: Int?

    private enum Metrics {
        static let leadingInset: CGFloat = 8
        static let itemGap: CGFloat = 4
        static let newTabButtonWidth: CGFloat = 28
        static let verticalInset: CGFloat = 4
        static let minItemWidth: CGFloat = 64
        static let maxItemWidth: CGFloat = 220
        static let cornerRadius: CGFloat = 6
        static let labelInset: CGFloat = 8
        static let closeSize: CGFloat = 16
        static let indicatorWidth: CGFloat = 2
        static let dragThreshold: CGFloat = 3
        static let dragAlpha: CGFloat = 0.35
        static let autopilotDotSize: CGFloat = 6
        static let autopilotDotGap: CGFloat = 5
        static let autopilotBorderWidth: CGFloat = 1
    }

    static let autopilotToolTipSuffix = " — Agent 駕駛中（點擊內容或按 Esc 接管）"
    static let fsdToolTipSuffix = " — FSD 全自動中（連按兩下 Esc 接管）"

    static func toolTip(title: String, control: TabControl) -> String {
        switch control {
        case .manual: return title
        case .autopilot: return title + autopilotToolTipSuffix
        case .fsd: return title + fsdToolTipSuffix
        }
    }

    /// `nil` = 人類駕駛，不顯示。
    static func indicatorColor(for control: TabControl) -> NSColor? {
        switch control {
        case .manual: return nil
        case .autopilot: return .controlAccentColor
        case .fsd: return .systemPurple
        }
    }

    func debugIndicator(for id: UUID) -> (dot: CGColor?, border: CGColor?, borderWidth: CGFloat, toolTip: String?) {
        let dot = autopilotDots[id].flatMap { $0.isHidden ? nil : $0.layer?.backgroundColor }
        let pill = pills[id]
        return (dot, pill?.layer?.borderColor, pill?.layer?.borderWidth ?? 0, pill?.toolTip)
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        setUpIndicator()
        setUpNewTabButton()
        // `.scopeTab` 是分頁排序，其餘是外部拖放。
        // **內容區不可以登記這些型別**：Chromium 自己的 view 已經登記，我們再收會偷走「拖檔案到頁面」。
        registerForDraggedTypes([.scopeTab, .URL, .fileURL, .string])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        indicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        applyStyles()
    }

    private func setUpIndicator() {
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = Metrics.indicatorWidth / 2
        indicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        indicator.isHidden = true
        addSubview(indicator)
    }

    private func setUpNewTabButton() {
        newTabButton.isBordered = false
        newTabButton.bezelStyle = .inline
        newTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新分頁")
        newTabButton.imagePosition = .imageOnly
        newTabButton.contentTintColor = .secondaryLabelColor
        newTabButton.target = self
        newTabButton.action = #selector(newTabTapped)
        newTabButton.toolTip = "新分頁（⌘T）"
        addSubview(newTabButton)
    }

    // MARK: - 資料

    func reload(tabs: [TabModel], activeID: UUID?) {
        self.activeID = activeID

        let incoming = Set(tabs.map(\.id))
        for id in pills.keys where !incoming.contains(id) {
            pills[id]?.removeFromSuperview()
            pills[id] = nil
            labels[id] = nil
            closers[id] = nil
            autopilotDots[id] = nil
            computedFrames[id] = nil
        }

        for tab in tabs {
            if pills[tab.id] == nil {
                createPill(for: tab)
            }
            labels[tab.id]?.stringValue = tab.title
            labels[tab.id]?.font = .systemFont(ofSize: 12, weight: tab.id == activeID ? .medium : .regular)
            pills[tab.id]?.toolTip = Self.toolTip(title: tab.title, control: tab.control)
            autopilotDots[tab.id]?.isHidden = !tab.control.isAgentControlled
        }
        self.tabs = tabs

        // 指示線必須在最上層。
        addSubview(indicator, positioned: .above, relativeTo: nil)

        applyStyles()
        needsLayout = true
    }

    private func createPill(for tab: TabModel) {
        let pill = NSView(frame: .zero)
        pill.wantsLayer = true
        pill.layer?.cornerRadius = Metrics.cornerRadius
        addSubview(pill)
        pills[tab.id] = pill

        let label = NSTextField(labelWithString: tab.title)
        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.alignment = .left
        pill.addSubview(label)
        labels[tab.id] = label

        let dot = NSView(frame: .zero)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = Metrics.autopilotDotSize / 2
        dot.isHidden = true
        pill.addSubview(dot)
        autopilotDots[tab.id] = dot

        let closer = NSButton(frame: .zero)
        closer.isBordered = false
        closer.bezelStyle = .inline
        closer.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "關閉分頁")
        closer.imagePosition = .imageOnly
        closer.contentTintColor = .secondaryLabelColor
        closer.target = self
        closer.action = #selector(closeTapped(_:))
        closer.identifier = NSUserInterfaceItemIdentifier(tab.id.uuidString)
        closer.toolTip = "關閉分頁"
        pill.addSubview(closer)
        closers[tab.id] = closer
    }

    private func applyStyles() {
        // layer 顏色不跟外觀自動更新，要在目前外觀下解析。
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for tab in tabs {
                let color = Self.indicatorColor(for: tab.control)
                pills[tab.id]?.layer?.borderWidth = color != nil ? Metrics.autopilotBorderWidth : 0
                pills[tab.id]?.layer?.borderColor = color?.withAlphaComponent(0.65).cgColor
                autopilotDots[tab.id]?.layer?.backgroundColor = color?.cgColor
            }
        }
        for tab in tabs {
            let isActive = tab.id == activeID
            pills[tab.id]?.layer?.backgroundColor = isActive
                ? NSColor.textBackgroundColor.cgColor
                : NSColor.clear.cgColor
            labels[tab.id]?.textColor = isActive ? .labelColor : .secondaryLabelColor
        }
        if let hoverID, hoverID != activeID, pendingDragID == nil {
            pills[hoverID]?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        }
    }

    // MARK: - 佈局

    override func layout() {
        super.layout()

        let count = CGFloat(tabs.count)
        let available = bounds.width
            - Metrics.leadingInset * 2
            - Metrics.newTabButtonWidth
            - Metrics.itemGap

        var width = count > 0
            ? (available - Metrics.itemGap * (count - 1)) / count
            : Metrics.maxItemWidth
        width = min(max(width, Metrics.minItemWidth), Metrics.maxItemWidth)

        let pillHeight = bounds.height - Metrics.verticalInset * 2
        var x = Metrics.leadingInset
        computedFrames.removeAll(keepingCapacity: true)

        for tab in tabs {
            let frame = NSRect(x: x, y: Metrics.verticalInset, width: width, height: pillHeight)
            computedFrames[tab.id] = frame
            pills[tab.id]?.frame = frame

            // 標題讓出圓點的位置。
            let dotShift = tab.control.isAgentControlled ? Metrics.autopilotDotSize + Metrics.autopilotDotGap : 0
            autopilotDots[tab.id]?.frame = NSRect(
                x: Metrics.labelInset,
                y: ((pillHeight - Metrics.autopilotDotSize) / 2).rounded(),
                width: Metrics.autopilotDotSize,
                height: Metrics.autopilotDotSize
            )
            let labelWidth = width - Metrics.labelInset * 2 - Metrics.closeSize - 4 - dotShift
            labels[tab.id]?.frame = NSRect(
                x: Metrics.labelInset + dotShift,
                y: (pillHeight - 16) / 2,
                width: max(labelWidth, 0),
                height: 16
            )
            closers[tab.id]?.frame = NSRect(
                x: width - Metrics.labelInset - Metrics.closeSize,
                y: (pillHeight - Metrics.closeSize) / 2,
                width: Metrics.closeSize,
                height: Metrics.closeSize
            )
            x += width + Metrics.itemGap
        }

        newTabButton.frame = NSRect(
            x: bounds.width - Metrics.leadingInset - Metrics.newTabButtonWidth,
            y: Metrics.verticalInset + 2,
            width: Metrics.newTabButtonWidth,
            height: pillHeight - 4
        )

        indicator.frame = NSRect(
            x: 0,
            y: Metrics.verticalInset,
            width: Metrics.indicatorWidth,
            height: pillHeight
        )
        if let currentInsertionIndex {
            positionIndicator(at: currentInsertionIndex)
        }
    }

    private func positionIndicator(at insertion: Int) {
        guard !tabs.isEmpty else {
            indicator.isHidden = true
            return
        }

        let x: CGFloat
        if insertion <= 0 {
            x = (computedFrames[tabs[0].id]?.minX ?? Metrics.leadingInset) - Metrics.itemGap / 2
        } else if insertion >= tabs.count {
            let lastMaxX = computedFrames[tabs[tabs.count - 1].id]?.maxX ?? bounds.width
            x = lastMaxX + Metrics.itemGap / 2
        } else {
            x = (computedFrames[tabs[insertion].id]?.minX ?? 0) - Metrics.itemGap / 2
        }

        indicator.frame = NSRect(
            x: x - Metrics.indicatorWidth / 2,
            y: Metrics.verticalInset,
            width: Metrics.indicatorWidth,
            height: bounds.height - Metrics.verticalInset * 2
        )
        indicator.isHidden = false
    }

    private func hideIndicator() {
        currentInsertionIndex = nil
        indicator.isHidden = true
    }

    // MARK: - 滑鼠

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let hit = tabID(at: point)
        if hit != hoverID {
            let previous = hoverID
            hoverID = hit
            if let previous, previous != activeID {
                pills[previous]?.layer?.backgroundColor = NSColor.clear.cgColor
            }
            if let hit, hit != activeID {
                pills[hit]?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let hoverID, hoverID != activeID {
            pills[hoverID]?.layer?.backgroundColor = NSColor.clear.cgColor
        }
        hoverID = nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let id = tabID(at: point) else {
            pendingDragID = nil
            dragStartPoint = nil
            return
        }
        onSelect?(id)
        pendingDragID = id
        dragStartPoint = point
    }

    override func mouseDragged(with event: NSEvent) {
        guard let id = pendingDragID, let start = dragStartPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        let distance = hypot(point.x - start.x, point.y - start.y)
        guard distance > Metrics.dragThreshold else { return }

        pendingDragID = nil
        dragStartPoint = nil
        beginDrag(for: id, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        pendingDragID = nil
        dragStartPoint = nil
    }

    private func tabID(at point: NSPoint) -> UUID? {
        for (id, rect) in computedFrames where rect.contains(point) {
            return id
        }
        return nil
    }

    // MARK: - 拖出

    private func beginDrag(for id: UUID, event: NSEvent) {
        guard let pill = pills[id],
              let tab = tabs.first(where: { $0.id == id })
        else { return }

        let size = pill.frame.size
        let item = NSDraggingItem(pasteboardWriter: pasteboardItem(for: id))
        item.setDraggingFrame(
            NSRect(origin: pill.frame.origin, size: size),
            contents: dragImage(title: tab.title, size: size)
        )

        pill.alphaValue = Metrics.dragAlpha
        hideIndicator()
        activeDragID = id

        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    private func pasteboardItem(for id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: .scopeTab)
        return item
    }

    /// 自己畫拖曳影像：`cacheDisplay` 抓不到來自 layer 的底色。
    private func dragImage(title: String, size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            let pill = NSBezierPath(
                roundedRect: rect.insetBy(dx: 1, dy: 1),
                xRadius: Metrics.cornerRadius,
                yRadius: Metrics.cornerRadius
            )
            NSColor.textBackgroundColor.withAlphaComponent(0.95).setFill()
            pill.fill()
            NSColor.separatorColor.setStroke()
            pill.lineWidth = 1
            pill.stroke()

            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
            let textRect = NSRect(
                x: Metrics.labelInset,
                y: (size.height - 16) / 2,
                width: size.width - Metrics.labelInset - Metrics.closeSize - 4,
                height: 16
            )
            (title as NSString).draw(in: textRect, withAttributes: attributes)
            return true
        }
    }

    @objc private func newTabTapped() {
        onNewTab?()
    }

    @objc private func closeTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let id = UUID(uuidString: raw)
        else { return }
        onClose?(id)
    }
}

// MARK: - NSDraggingSource

extension TabStripView: NSDraggingSource {

    /// 只在應用程式內允許移動；拖出所有視窗由 `endedAt` 處理。
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let dragged = activeDragID
        activeDragID = nil
        if let pending = pendingDragID {
            pills[pending]?.alphaValue = 1
        }
        for (_, pill) in pills {
            pill.alphaValue = 1
        }
        pendingDragID = nil
        dragStartPoint = nil
        hideIndicator()
        applyStyles()

        // 空的 `operation` 代表沒有任何目標接受：可能是拖出視窗，也可能是按 ESC，
        // AppKit 不分辨，由殼層再判斷（見 `TabDragOut.decide`）。
        if operation.isEmpty, let dragged {
            finishDragOut(dragged, at: screenPoint)
        }
    }

    /// 抽出來給診斷用：`NSDraggingSession` 沒有公開的 initializer。
    func finishDragOut(_ id: UUID, at screenPoint: NSPoint) {
        onDragOutTab?(id, screenPoint)
    }

    /// 診斷用：與真的拖出走同一條路。
    func debugEndDragOut(_ id: UUID, at screenPoint: NSPoint) {
        finishDragOut(id, at: screenPoint)
    }
}

// MARK: - 放置目標

extension TabStripView {

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        offeredOperation(for: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        offeredOperation(for: sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hideIndicator()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropKind(for: sender) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { hideIndicator() }

        switch dropKind(for: sender) {
        case .moveTab(let id, let insertion):
            guard let from = tabs.firstIndex(where: { $0.id == id }) else { return false }
            guard let destination = TabDropResolution.destinationIndex(
                insertionIndex: insertion,
                from: from,
                count: tabs.count
            ) else { return false }
            onMove?(id, destination)
            return true

        case .openURLs(let urls):
            onOpenDroppedURLs?(urls)
            return true

        case nil:
            return false
        }
    }

    // MARK: - 這是哪一種拖放

    private enum DropKind {
        case moveTab(UUID, Int)
        case openURLs([URL])
    }

    /// `nil` = 不接受（已記下原因）。`draggingEntered` 與 `performDragOperation` 共用，判斷才會一致。
    private func dropKind(for sender: any NSDraggingInfo) -> DropKind? {
        // 分頁排序。
        if sender.draggingSource is TabStripView {
            updateInsertionIndex(for: sender)
            guard let raw = sender.draggingPasteboard.string(forType: .scopeTab),
                  let id = UUID(uuidString: raw),
                  let insertion = currentInsertionIndex else {
                lastDropRejection = "內部拖放讀不到 tab id"
                return nil
            }
            return .moveTab(id, insertion)
        }

        // 外部：網址／檔案／看起來像網址的文字。
        let payload = DroppedPayload(pasteboard: sender.draggingPasteboard)
        guard let url = payload.navigableURL() else {
            lastDropRejection = "pasteboard 沒有可開啟的網址"
                + "（url=\(payload.url?.absoluteString ?? "nil")"
                + " file=\(payload.fileURL?.lastPathComponent ?? "nil")"
                + " text=\(payload.text.map { String($0.prefix(40)) } ?? "nil")）"
            return nil
        }
        lastDropRejection = nil
        // 外部拖放一律加到最後，指示線也放在那裡。
        if currentInsertionIndex != tabs.count {
            currentInsertionIndex = tabs.count
            positionIndicator(at: tabs.count)
        }
        return .openURLs([url])
    }

    private func offeredOperation(for sender: any NSDraggingInfo) -> NSDragOperation {
        switch dropKind(for: sender) {
        case .moveTab: return .move
        case .openURLs: return .copy
        case nil:
            hideIndicator()
            return []
        }
    }

    private func updateInsertionIndex(for sender: any NSDraggingInfo) {
        let point = convert(sender.draggingLocation, from: nil)
        let boundaries = tabs.compactMap { computedFrames[$0.id]?.midX }
        let insertion = TabDropResolution.insertionIndex(cursorX: point.x, boundaries: boundaries)
        guard insertion != currentInsertionIndex else { return }
        currentInsertionIndex = insertion
        positionIndicator(at: insertion)
    }
}
