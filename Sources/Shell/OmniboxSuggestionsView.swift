import AppKit
import Browser

/// 網址欄下方的歷史候補清單（最多 6 筆）。
///
/// 與網址欄一樣是**浮層**：明確 frame，由 `BrowserRootView.layout()` 放在
/// 網址欄正下方，不改變內容區尺寸（不會令 CEF 收到 `WasResized`）。
///
/// 這個 view **不拿鍵盤**：焦點一直留在網址欄的 field editor，↑／↓／Enter
/// 由 `OmniboxView` 轉來。點擊一列由 `mouseDown` 收，而這個 view 與它的列
/// 都不接受 first responder —— 點下去不會把焦點從輸入框搶走。
@MainActor
final class OmniboxSuggestionsView: NSView {

    static let rowHeight: CGFloat = 40
    static let verticalPadding: CGFloat = 4
    static let gap: CGFloat = 4

    /// 點了一列。
    var onPick: ((HistoryEntry) -> Void)?

    private(set) var entries: [HistoryEntry] = []
    /// 目前高亮的列（`nil` = 沒有選，Enter 用輸入框的原文）。
    private(set) var selectedIndex: Int?
    private var rows: [OmniboxSuggestionRow] = []

    var selectedEntry: HistoryEntry? {
        selectedIndex.flatMap { entries.indices.contains($0) ? entries[$0] : nil }
    }

    /// 依目前筆數算出的高度。0 筆 = 0（view 會隱藏）。
    var preferredHeight: CGFloat {
        entries.isEmpty ? 0 : CGFloat(entries.count) * Self.rowHeight + Self.verticalPadding * 2
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        shadow = NSShadow()
        updateColors()
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    // MARK: - 資料

    /// 換一組候補。選取重設為「沒有選」：使用者還在打字，Enter 應該用他打的字，
    /// 而不是一個他沒有指過的候補。
    func update(_ newEntries: [HistoryEntry]) {
        entries = newEntries
        selectedIndex = nil
        rebuildRows()
        isHidden = entries.isEmpty
        superview?.needsLayout = true
    }

    func clear() {
        update([])
    }

    /// ↓ = +1、↑ = -1。到頭（↑ 越過第一列）回到「沒有選」。
    func moveSelection(by delta: Int) {
        guard !entries.isEmpty else { return }
        let next: Int?
        switch (selectedIndex, delta > 0) {
        case (nil, true): next = 0
        case (nil, false): next = entries.count - 1
        case let (index?, true): next = min(index + 1, entries.count - 1)
        case let (index?, false): next = index == 0 ? nil : index - 1
        }
        selectedIndex = next
        refreshHighlight()
    }

    // MARK: - 佈局

    private func rebuildRows() {
        rows.forEach { $0.removeFromSuperview() }
        rows = entries.map { entry in
            let row = OmniboxSuggestionRow(entry: entry)
            addSubview(row)
            return row
        }
        needsLayout = true
        refreshHighlight()
    }

    override func layout() {
        super.layout()
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: 4,
                               y: Self.verticalPadding + CGFloat(index) * Self.rowHeight,
                               width: max(bounds.width - 8, 0),
                               height: Self.rowHeight)
        }
    }

    private func refreshHighlight() {
        for (index, row) in rows.enumerated() {
            row.isHighlighted = index == selectedIndex
        }
    }

    // MARK: - 滑鼠

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = rows.firstIndex(where: { $0.frame.contains(point) }) else { return }
        selectedIndex = index
        refreshHighlight()
        onPick?(entries[index])
    }

    // 子視圖（文字標籤）不攔滑鼠：點哪裡都由這一層處理。
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) && !isHidden ? self : nil
    }

    // MARK: - 外觀

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        rows.forEach { $0.updateColors() }
    }

    private func updateColors() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}

/// 一列：標題（主色）＋ 網址（次要色）。
@MainActor
final class OmniboxSuggestionRow: NSView {

    let entry: HistoryEntry
    private let titleLabel = NSTextField(labelWithString: "")
    private let urlLabel = NSTextField(labelWithString: "")

    var isHighlighted = false {
        didSet { if oldValue != isHighlighted { updateColors() } }
    }

    init(entry: HistoryEntry) {
        self.entry = entry
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6

        titleLabel.stringValue = entry.title.isEmpty ? entry.url : entry.title
        titleLabel.font = .systemFont(ofSize: 13)
        urlLabel.stringValue = entry.url
        urlLabel.font = .systemFont(ofSize: 11)
        for label in [titleLabel, urlLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.cell?.truncatesLastVisibleLine = true
            label.maximumNumberOfLines = 1
            addSubview(label)
        }
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = max(bounds.width - 20, 0)
        titleLabel.frame = NSRect(x: 10, y: 4, width: width, height: 17)
        urlLabel.frame = NSRect(x: 10, y: 21, width: width, height: 15)
    }

    func updateColors() {
        layer?.backgroundColor = isHighlighted
            ? NSColor.selectedContentBackgroundColor.cgColor
            : NSColor.clear.cgColor
        titleLabel.textColor = isHighlighted ? .alternateSelectedControlTextColor : .labelColor
        urlLabel.textColor = isHighlighted
            ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8)
            : .secondaryLabelColor
    }
}
