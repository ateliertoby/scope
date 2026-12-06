import AppKit
import Browser

/// 網址欄。
///
/// **常駐**在 `NavigationToolbarView` 裡（2026-12 起；之前是 ⌘L 才出現的浮層）。
/// 平時顯示目前分頁的網址（`setDisplayURL`）；聚焦編輯時 `isPresenting == true`，
/// 收起（Enter／Esc／點回頁面）時還原成目前網址。
///
/// 位置由 `NavigationToolbarView.layout()` 以明確 frame 決定，不用 Auto Layout：
/// 這個視圖樹已經有兩次「約束正確但實機不繪製」的紀錄，不值得再賭一次。
/// 候補清單（`suggestions`）仍然是浮層，不改變內容區尺寸。
@MainActor
final class OmniboxView: NSView {

    let field: NSTextField = OmniboxField()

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
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        updateColors()

        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "搜尋或輸入網址（⌘L）"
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

        (field as? OmniboxField)?.onFocus = { [weak self] in
            self?.beginEditingSession()
        }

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
        isPresenting = true
        field.stringValue = text
        field.selectText(nil)
        updateColors()
    }

    /// 收起編輯狀態：清候補、輸入框還原成目前網址。網址欄本身仍然顯示。
    func dismiss() {
        isPresenting = false
        suggestions.clear()
        field.stringValue = displayURL
        updateColors()
    }

    /// 目前分頁的網址（`about:blank` 由呼叫端轉成空字串）。
    /// 使用者正在編輯時只記下來，不蓋掉他打到一半的字。
    func setDisplayURL(_ url: String) {
        displayURL = url
        if !isPresenting, field.stringValue != url {
            field.stringValue = url
        }
    }

    /// 使用者直接點進輸入框（不經 ⌘L）。
    private func beginEditingSession() {
        guard !isPresenting else { return }
        isPresenting = true
        updateColors()
    }

    /// 放一組候補到下拉清單（空陣列 = 收起）。網址欄沒開著時忽略。
    func showSuggestions(_ entries: [HistoryEntry]) {
        guard isPresenting else { return }
        suggestions.update(entries)
    }

    /// 正在編輯（⌘L 或點進輸入框）。鍵盤守衛（`focusActiveContent`）靠它判斷
    /// 「使用者正在打字，不要搶焦點」。
    private(set) var isPresenting = false

    private var displayURL = ""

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
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            layer?.borderColor = (isPresenting
                ? NSColor.controlAccentColor.withAlphaComponent(0.8)
                : NSColor.separatorColor).cgColor
        }
        layer?.borderWidth = isPresenting ? 2 : 1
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

    func controlTextDidBeginEditing(_ notification: Notification) {
        beginEditingSession()
    }

    func controlTextDidChange(_ notification: Notification) {
        beginEditingSession()
        onQueryChanged?(field.stringValue)
    }

    /// 失焦（例如點回頁面）＝ 放棄編輯。
    ///
    /// **Enter 例外**：NSTextField 先送這個通知、**之後**才送 `action`。
    /// 若在這裡就把輸入框還原成舊網址，`commit()` 讀到的會是舊網址而不是
    /// 使用者打的字。Enter 的收尾由 `onCommit` → `dismiss()` 負責。
    func controlTextDidEndEditing(_ notification: Notification) {
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        guard movement != NSTextMovement.return.rawValue, isPresenting else { return }
        dismiss()
    }
}

/// 只為了收到「被點進去」：`controlTextDidBeginEditing` 要等第一個字才觸發，
/// 但使用者點進網址欄那一刻就應該進入編輯狀態（焦點框、不被搶焦點）。
@MainActor
private final class OmniboxField: NSTextField {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }
}
