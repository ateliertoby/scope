import AppKit

/// 頁內搜尋列（⌘F）。
///
/// 與網址欄一樣是**浮在內容區上方的覆蓋層**，不改變 `contentContainer` 的
/// 尺寸：改變尺寸會令 CEF 收到 `WasResized` 並重新排版頁面，而使用者只是
/// 想找一個字。
///
/// 位置在右上（網址欄在左上，兩者不會爭位）。刻意不用 `NSSearchField`：
/// 它有自己的 bezel 與取消按鈕，在深色外觀下會出現「框是淺色、字是淺色」
/// 這種只看截圖才發現的問題（M2 C3 撞過一次）。這裡自畫一個框，顏色全部
/// 跟系統語意色走。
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

    /// 使用者改了查詢字（每次按鍵）。
    var onQueryChange: ((String) -> Void)?
    /// Enter／向下箭嘴（在輸入框裡按 Enter 也是這個）。
    var onNext: (() -> Void)?
    /// ⇧Enter／向上箭嘴。
    var onPrevious: (() -> Void)?
    /// ESC 或右上角的 ×。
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

    /// 顯示並**搶焦點**。
    ///
    /// 與用量面板（⌘⇧E）相反：面板是「我想看」，搶焦點會打斷打字；
    /// find bar 是「我要打」，不搶焦點等於按了 ⌘F 之後打的字全部掉進頁面。
    func present(query: String) {
        field.stringValue = query
        isHidden = false
        field.selectText(nil)
        // selectText 會把 field editor 裝上，但視窗不是 key 的時候它仍然
        // 不是 first responder；補一次明確的指定。
        window?.makeFirstResponder(field)
    }

    func dismiss() {
        // 收起之前一定要交出 field editor：NSTextField 被隱藏時不會自動
        // 放棄 first responder，於是「看不見的輸入框」繼續吃掉所有按鍵，
        // 症狀是「關了 find bar，但頁面完全打不到字」。
        if isEditing {
            window?.makeFirstResponder(nil)
        }
        isHidden = true
    }

    var isPresenting: Bool { !isHidden }

    /// 游標是不是真的在輸入框裡。判斷要用 field editor（`NSTextView`），
    /// 不是 `field` 本身：NSTextField 開始編輯之後，first responder 是
    /// 它的 field editor，不是它。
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

    /// 診斷用：`n/m` 那一格現在寫甚麼。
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
        // 按鈕不可以搶 first responder：使用者打完字按「下一個」之後，
        // 游標應該還在輸入框裡（否則再打的字會掉進頁面，看起來像「打不到字」）。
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

    /// Enter／⇧Enter／ESC。
    ///
    /// 全部經由 field editor 的 `doCommandBy` 進來：NSTextField 的 `action`
    /// 只會在「沒有 modifier 的 Enter」觸發，⇧Enter 與 ESC 收不到。
    /// ⇧Enter 要靠 `currentEvent` 的 modifierFlags 分辨 —— field editor 不會
    /// 給我們第二個 selector。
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
