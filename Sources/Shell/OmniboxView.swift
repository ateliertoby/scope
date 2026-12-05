import AppKit
import Browser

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
    /// 使用者改了輸入框的字（每打一個字一次）。外面據此查歷史，再呼叫
    /// `showSuggestions(_:)` 把結果放回來。
    var onQueryChanged: ((String) -> Void)?

    /// 歷史候補清單。**不是這個 view 的子視圖**：它要畫在網址欄下方、
    /// 超出網址欄的 bounds，所以由 `BrowserRootView` 加到同一層並定位。
    let suggestions = OmniboxSuggestionsView()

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

        suggestions.onPick = { [weak self] entry in
            self?.onCommit?(entry.url)
        }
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
        suggestions.clear()
    }

    /// 放一組候補到下拉清單（空陣列 = 收起）。網址欄沒開著時忽略。
    func showSuggestions(_ entries: [HistoryEntry]) {
        guard isPresenting else { return }
        suggestions.update(entries)
    }

    var isPresenting: Bool { !isHidden }

    /// 診斷用：目前輸入框裡的字。
    var currentText: String { field.stringValue }

    @objc private func commit() {
        // 有高亮的候補就用它的網址；否則照舊用輸入框的原文。
        onCommit?(suggestions.selectedEntry?.url ?? field.stringValue)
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
        // ↑／↓ 只在有候補時攔下；沒有候補時交回 field editor（移到行首／行尾）。
        if selector == #selector(NSResponder.moveDown(_:)), !suggestions.entries.isEmpty {
            suggestions.moveSelection(by: 1)
            return true
        }
        if selector == #selector(NSResponder.moveUp(_:)), !suggestions.entries.isEmpty {
            suggestions.moveSelection(by: -1)
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        onQueryChanged?(field.stringValue)
    }
}
