import AppKit

/// 頁內搜尋列（⌘F）。**浮層**，不改變 `contentContainer` 的尺寸，否則 CEF 會重新排版頁面。
/// 不用 `NSSearchField`：它自帶的 bezel 在深色外觀下顏色不對。
@MainActor
final class FindBarView: NSView {

    static let height: CGFloat = 30
    static let width: CGFloat = 332
    static let topInset: CGFloat = 8
    static let trailingInset: CGFloat = 12

    let field = NSTextField()
    private let countLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()

    var onQueryChange: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        updateColors()

        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "在頁面中尋找"
        field.delegate = self
        field.target = self
        field.action = #selector(goNext)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.alignment = .right
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countLabel)

        configure(previousButton, symbol: "chevron.up", action: #selector(goPrevious),
                  tooltip: "上一個（⇧Enter）")
        configure(nextButton, symbol: "chevron.down", action: #selector(goNext),
                  tooltip: "下一個（Enter）")
        configure(closeButton, symbol: "xmark", action: #selector(closeTapped),
                  tooltip: "關閉（Esc）")

        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),

            countLabel.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 6),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.widthAnchor.constraint(equalToConstant: 54),

            previousButton.leadingAnchor.constraint(equalTo: countLabel.trailingAnchor, constant: 2),
            previousButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            nextButton.leadingAnchor.constraint(equalTo: previousButton.trailingAnchor, constant: 0),
            nextButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.leadingAnchor.constraint(equalTo: nextButton.trailingAnchor, constant: 2),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])

        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    // MARK: - 顯示 / 收起

    /// 顯示並**搶焦點**，否則使用者打的字會掉進頁面。
    func present(query: String) {
        field.stringValue = query
        isHidden = false
        field.selectText(nil)
        // 視窗不是 key 時，`selectText` 之後仍然不是 first responder，要明確指定。
        window?.makeFirstResponder(field)
    }

    func dismiss() {
        // 隱藏 NSTextField 不會自動放棄 first responder，看不見的輸入框會繼續吃掉按鍵。
        if isEditing {
            window?.makeFirstResponder(nil)
        }
        isHidden = true
    }

    var isPresenting: Bool { !isHidden }

    /// 編輯中的 first responder 是 field editor，不是 `field` 本身。
    var isEditing: Bool {
        guard let editor = field.currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    /// 換 tab 時更新內容，**不搶焦點、不觸發搜尋**。
    func update(query: String, summary: String) {
        if field.stringValue != query {
            field.stringValue = query
        }
        countLabel.stringValue = summary
    }

    var currentQuery: String { field.stringValue }

    var debugSummary: String { countLabel.stringValue }

    // MARK: - 內部

    private func configure(_ button: NSButton, symbol: String, action: Selector, tooltip: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.bezelStyle = .inline
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = action
        button.toolTip = tooltip
        // 不可以搶 first responder，按完之後游標要留在輸入框。
        button.refusesFirstResponder = true
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        addSubview(button)
    }

    @objc private func goNext() { onNext?() }
    @objc private func goPrevious() { onPrevious?() }
    @objc private func closeTapped() { onClose?() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        field.textColor = .labelColor
    }
}

extension FindBarView: NSTextFieldDelegate {

    func controlTextDidChange(_ obj: Notification) {
        onQueryChange?(field.stringValue)
    }

    /// NSTextField 的 `action` 收不到 ⇧Enter 與 ESC，所以全部經 `doCommandBy`；
    /// ⇧Enter 要靠 `currentEvent` 的 modifierFlags 分辨。
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        if ProcessInfo.processInfo.environment["SCOPE_FIND_TRACE"] != nil {
            let appFlags = NSApp.currentEvent.map { "\($0.type.rawValue)/\($0.modifierFlags.rawValue)" } ?? "nil"
            let winFlags = window?.currentEvent.map { "\($0.type.rawValue)/\($0.modifierFlags.rawValue)" } ?? "nil"
            print("[find-trace] doCommandBy \(selector) app=\(appFlags) win=\(winFlags)")
        }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                onPrevious?()
            } else {
                onNext?()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        case #selector(NSResponder.moveUp(_:)):
            onPrevious?()
            return true
        case #selector(NSResponder.moveDown(_:)):
            onNext?()
            return true
        default:
            return false
        }
    }
}
