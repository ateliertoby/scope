import AppKit
import Browser

/// **常駐**在 `NavigationToolbarView` 裡的網址欄。平時顯示目前網址；編輯時 `isPresenting == true`，收起時還原。
@MainActor
final class OmniboxView: NSView {

    let field: NSTextField = OmniboxField()

    /// 參數是未解析的原始輸入。
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    /// 外面據此查歷史，再呼叫 `showSuggestions(_:)` 放回結果。
    var onQueryChanged: ((String) -> Void)?

    /// **不是這個 view 的子視圖**：它超出網址欄的 bounds，由 `BrowserRootView` 加入並定位。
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

    /// 顯示並取得鍵盤。`selectText(nil)` 會同時全選，打第一個字就取代舊網址。
    func present(text: String) {
        isPresenting = true
        field.stringValue = text
        field.selectText(nil)
        updateColors()
    }

    /// 收起編輯狀態，網址欄本身仍然顯示。
    func dismiss() {
        isPresenting = false
        activeInlineCompletion = nil
        suppressInlineCompletion = false
        suggestions.clear()
        field.stringValue = displayURL
        updateColors()
    }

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

    /// 空陣列 = 收起。沒有在編輯時忽略。
    func showSuggestions(_ entries: [HistoryEntry]) {
        guard isPresenting else { return }
        suggestions.update(entries)
        applyInlineCompletion(from: entries)
    }

    // MARK: - 行內補全

    /// 剛按了刪除鍵：這一次變更不要補全，否則反白的建議永遠刪不掉。
    private var suppressInlineCompletion = false
    /// 目前反白的建議；Enter 時用它的 `targetURL`。
    private var activeInlineCompletion: InlineCompletion?
    /// 我們自己改文字時為 true，避免當成使用者輸入。
    private var isApplyingInlineCompletion = false

    /// 輸入框變成 `typed|suffix`（suffix 反白），只在使用者往尾端打字時做。
    /// IME 組字中**絕對不碰**（改掉 marked text 會打斷組字）；游標不在尾端或有選取範圍也不補。
    private func applyInlineCompletion(from entries: [HistoryEntry]) {
        guard isPresenting,
              !suppressInlineCompletion,
              let editor = field.currentEditor() as? NSTextView,
              !editor.hasMarkedText() else { return }
        let typed = editor.string
        let length = (typed as NSString).length
        let selection = editor.selectedRange()
        guard selection.location == length, selection.length == 0,
              let completion = HistoryRanker.inlineCompletion(for: typed, topMatches: entries)
        else { return }

        isApplyingInlineCompletion = true
        defer { isApplyingInlineCompletion = false }
        activeInlineCompletion = completion
        editor.string = completion.fullText
        // NSRange 是 UTF-16 單位，要用 `NSString.length`。
        editor.setSelectedRange(NSRange(location: length,
                                        length: (completion.suffix as NSString).length))
    }

    /// 正在編輯。`focusActiveContent` 靠它判斷不要搶焦點。
    private(set) var isPresenting = false

    private var displayURL = ""

    var currentText: String { field.stringValue }

    @objc private func commit() {
        // 優先順序：高亮的候補 > 有效的行內補全 > 輸入框原文。
        if let url = suggestions.selectedEntry?.url {
            onCommit?(url)
            return
        }
        let text = field.stringValue
        if let completion = activeInlineCompletion, completion.fullText == text {
            onCommit?(completion.targetURL)
            return
        }
        onCommit?(text)
    }

    override func mouseDown(with event: NSEvent) {
        // 點到輸入框左右留白也視為點進網址欄。
        if !isPresenting {
            field.selectText(nil)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        // layer 的顏色不會跟隨外觀自動更新。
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

    /// NSTextField 的 `action` 收不到 Esc，只能經 field editor 的 `doCommandBy:`。
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        // 記下「這次變更不要補全」，然後交回 AppKit 照常刪。
        if selector == #selector(NSResponder.deleteBackward(_:))
            || selector == #selector(NSResponder.deleteForward(_:))
            || selector == #selector(NSResponder.deleteWordBackward(_:))
            || selector == #selector(NSResponder.deleteToBeginningOfLine(_:)) {
            suppressInlineCompletion = true
            activeInlineCompletion = nil
            return false
        }
        // 只在有候補時攔下 ↑／↓。選了某一列就不再沿用行內補全的目標。
        if selector == #selector(NSResponder.moveDown(_:)), !suggestions.entries.isEmpty {
            activeInlineCompletion = nil
            suggestions.moveSelection(by: 1)
            return true
        }
        if selector == #selector(NSResponder.moveUp(_:)), !suggestions.entries.isEmpty {
            activeInlineCompletion = nil
            suggestions.moveSelection(by: -1)
            return true
        }
        return false
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        beginEditingSession()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard !isApplyingInlineCompletion else { return }
        beginEditingSession()
        activeInlineCompletion = nil
        // `onQueryChanged` 會同步呼叫 `showSuggestions(_:)`，所以之後才重設。
        onQueryChanged?(field.stringValue)
        suppressInlineCompletion = false
    }

    /// 失焦 ＝ 放棄編輯。**Enter 例外**：NSTextField 先送這個通知、之後才送 `action`，
    /// 在這裡還原的話 `commit()` 會讀到舊網址。
    func controlTextDidEndEditing(_ notification: Notification) {
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        guard movement != NSTextMovement.return.rawValue, isPresenting else { return }
        dismiss()
    }
}

/// 只為了收到「被點進去」：`controlTextDidBeginEditing` 要等第一個字才觸發。
@MainActor
private final class OmniboxField: NSTextField {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocus?()
            // 點擊時 AppKit 先呼叫 becomeFirstResponder，再由 field editor 把全選蓋成游標。
            // 排到 RunLoop 的 `.default` 模式，等 mouseUp 之後沒有拖選才全選。
            if NSApp.currentEvent?.type == .leftMouseDown {
                RunLoop.main.perform(inModes: [.default]) { [weak self] in
                    guard let self,
                          let editor = self.currentEditor(),
                          editor.selectedRange.length == 0 else { return }
                    editor.selectAll(nil)
                }
            }
        }
        return accepted
    }
}
