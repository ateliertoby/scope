import AppKit
import Browser

extension NSPasteboard.PasteboardType {
    static let scopeTab = NSPasteboard.PasteboardType("app.scope.tab")
}

/// tab strip。
///
/// **踩過的坑（值得記住）**：整條 strip 在實機上完全不顯示，但 layer 幾何、
/// 掛載、opacity、子視圖 frame、`contents` 全部正確。我先後誤判為
/// 「`drawRect` 在 layer-backed 樹裡失效」、「`isFlipped` 造成錯位」、
/// 「Auto Layout + contentLayoutGuide 定位錯誤」，三次改寫都冇用。
///
/// 真正原因：**z-order 混用 layer-backed 與非 layer-backed 的同層視圖**。
/// `TabStripView` 先 `addSubview`、`ContentContainerView`（`wantsLayer = true`）
/// 後加，結果先加入那個被合成漏掉。把 strip 改成**最後加入**（即最上層）即刻正常。
///
/// 教訓：視圖唔顯示時，先懷疑 z-order 同 layer backing 的混用，
/// 唔好一開始就懷疑自己的繪製程式碼。
@MainActor
final class TabStripView: NSView {

    static let height: CGFloat = 36

    /// tab 被拖到新位置。參數為 (tab id, 目標索引)。
    var onMove: ((UUID, Int) -> Void)?
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onNewTab: (() -> Void)?

    private var tabs: [TabModel] = []
    private var activeID: UUID?
    private var hoverID: UUID?

    private var pills: [UUID: NSView] = [:]
    private var labels: [UUID: NSTextField] = [:]
    private var closers: [UUID: NSButton] = [:]
    private var computedFrames: [UUID: NSRect] = [:]

    private let newTabButton = NSButton()
    private let indicator = NSView()
    private var trackingAreaRef: NSTrackingArea?

    private var pendingDragID: UUID?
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
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        setUpIndicator()
        setUpNewTabButton()
        registerForDraggedTypes([.scopeTab])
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
            computedFrames[id] = nil
        }

        for tab in tabs {
            if pills[tab.id] == nil {
                createPill(for: tab)
            }
            labels[tab.id]?.stringValue = tab.title
            labels[tab.id]?.font = .systemFont(ofSize: 12, weight: tab.id == activeID ? .medium : .regular)
            pills[tab.id]?.toolTip = tab.title
        }
        self.tabs = tabs

        // 指示線必須在最上層（同一個 z-order 教訓）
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

            let labelWidth = width - Metrics.labelInset * 2 - Metrics.closeSize - 4
            labels[tab.id]?.frame = NSRect(
                x: Metrics.labelInset,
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

        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    private func pasteboardItem(for id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: .scopeTab)
        return item
    }

    /// 自己畫拖曳影像，不用 `cacheDisplay`：pill 的底色來自 layer 屬性，
    /// `cacheDisplay` 抓不到；而且自己畫可以保證任何外觀下都一致。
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

    /// 只在應用程式內允許移動。拖出窗外會顯示「不可放置」，
    /// 放手就彈回原位 —— 這樣 C3 不需要處理「拖出成新視窗」。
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
        if let pending = pendingDragID {
            pills[pending]?.alphaValue = 1
        }
        // 所有 pill 復原透明度（拖曳期間只有被拖那個變淡）
        for (_, pill) in pills {
            pill.alphaValue = 1
        }
        pendingDragID = nil
        dragStartPoint = nil
        hideIndicator()
        applyStyles()
    }
}

// MARK: - 放置目標

extension TabStripView {

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateInsertionIndex(for: sender)
        return sender.draggingSource is TabStripView ? .move : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateInsertionIndex(for: sender)
        return sender.draggingSource is TabStripView ? .move : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hideIndicator()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingSource is TabStripView
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { hideIndicator() }

        guard let raw = sender.draggingPasteboard.string(forType: .scopeTab),
              let id = UUID(uuidString: raw),
              let insertion = currentInsertionIndex,
              let from = tabs.firstIndex(where: { $0.id == id })
        else { return false }

        guard let destination = TabDropResolution.destinationIndex(
            insertionIndex: insertion,
            from: from,
            count: tabs.count
        ) else { return false }

        onMove?(id, destination)
        return true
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
