import AppKit

/// 網址欄。
///
/// 是一個**覆蓋在內容區上方的浮層**，不是重新排版：顯示它不會令頁面位移，
/// 關掉之後頁面也不需要重繪。這對 M1 很重要 —— 改變 CEF 視圖的尺寸會觸發
/// `WasResized()`，而不是每個網址欄開關都應該讓 renderer 重新 layout。
///
/// 刻意用明確 frame（由 `BrowserRootView.layout()` 定位），不用 Auto Layout：
/// 這個視圖樹已經有兩次「約束正確但實機不繪製」的紀錄，不值得再賭一次。
@MainActor
final class OmniboxView: NSView {

    static let height: CGFloat = 34
    /// 與內容區上緣的距離。
    static let topInset: CGFloat = 8
    static let horizontalInset: CGFloat = 12

    let field = NSTextField()

    /// Enter。參數是原始輸入字串（未解析）。
    var onCommit: ((String) -> Void)?
    /// Esc。
    var onCancel: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        updateColors()

        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "輸入網址或搜尋，Enter 前往，Esc 取消"
        field.target = self
        field.action = #selector(commit)
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)

        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    /// 顯示並取得鍵盤。
    ///
    /// `selectText(nil)` 而不是 `makeFirstResponder(field)`：前者會同時全選，
    /// 使用者打第一個字就取代舊網址 —— 這是所有瀏覽器的行為。
    func present(text: String) {
        field.stringValue = text
        isHidden = false
        field.selectText(nil)
    }

    func dismiss() {
        isHidden = true
    }

    var isPresenting: Bool { !isHidden }

    /// 診斷用：目前輸入框裡的字。
    var currentText: String { field.stringValue }

    @objc private func commit() {
        onCommit?(field.stringValue)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        // layer 的顏色不會跟隨外觀自動更新，所以要手動刷新。
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}

extension OmniboxView: NSTextFieldDelegate {

    /// Esc。NSTextField 的 Enter 走 `action`，但 Esc 只能經由 field editor 的
    /// `doCommandBy:` 收到 —— 沒有這一段，Esc 會變成「嗶一聲，什麼都不做」。
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }
}
