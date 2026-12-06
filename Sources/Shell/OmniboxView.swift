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
        activeInlineCompletion = nil
        suppressInlineCompletion = false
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
        applyInlineCompletion(from: entries)
    }

    // MARK: - 行內補全

    /// 剛按了刪除鍵：這一次文字變更不要再補回去（否則反白的建議刪掉又冒出來，
    /// 使用者永遠刪不掉）。下一次往前打字時由 `controlTextDidChange` 重設。
    private var suppressInlineCompletion = false
    /// 目前輸入框裡反白的那段建議；Enter 時用它的 `targetURL`。
    private var activeInlineCompletion: InlineCompletion?
    /// 我們自己改輸入框文字時為 true，避免當成使用者輸入。
    private var isApplyingInlineCompletion = false

    /// 輸入框變成 `typed|suffix`（suffix 反白）。只在「使用者剛往尾端打了一個字」
    /// 這種毫無歧義的情況下做：
    /// - IME 組字中（注音、拼音、假名）**絕對不碰** —— 改掉 marked text 會打斷組字；
    /// - 游標不在尾端或有選取範圍：使用者在中間編輯，補全會把他的字蓋掉。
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
        // NSRange 是 UTF-16 單位：用 NSString.length，非 ASCII 字元才不會選歪。
        editor.setSelectedRange(NSRange(location: length,
                                        length: (completion.suffix as NSString).length))
    }

    /// 正在編輯（⌘L 或點進輸入框）。鍵盤守衛（`focusActiveContent`）靠它判斷
    /// 「使用者正在打字，不要搶焦點」。
    private(set) var isPresenting = false

    private var displayURL = ""

    /// 診斷用：目前輸入框裡的字。
    var currentText: String { field.stringValue }

    @objc private func commit() {
        // 優先順序：↑／↓ 高亮的候補 > 仍然有效的行內補全 > 輸入框原文。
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
        // 刪除：記下「這次變更不要補全」，然後交回 AppKit 照常刪。
        // 有反白的建議時，第一下 Backspace 只會刪掉反白那段，使用者打的字原封不動。
        if selector == #selector(NSResponder.deleteBackward(_:))
            || selector == #selector(NSResponder.deleteForward(_:))
            || selector == #selector(NSResponder.deleteWordBackward(_:))
            || selector == #selector(NSResponder.deleteToBeginningOfLine(_:)) {
            suppressInlineCompletion = true
            activeInlineCompletion = nil
            return false
        }
        // ↑／↓ 只在有候補時攔下；沒有候補時交回 field editor（移到行首／行尾）。
        // 明確選了下拉清單的某一列，就不再沿用行內補全的目標。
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
        // `onQueryChanged` 同步呼叫 `showSuggestions(_:)`；之後才重設，
        // 刪除鍵造成的這一次變更才不會被補回去。
        onQueryChanged?(field.stringValue)
        suppressInlineCompletion = false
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
        if accepted {
            onFocus?()
            // NSWindow 處理點擊時先呼叫 becomeFirstResponder，再把同一個 leftMouseDown
            // 交給 field editor 進入 .eventTracking 迴圈（後者會把全選蓋成游標）。
            // 用 RunLoop `.default` 模式（不會在 .eventTracking 期間提早跑），等 mouseUp
            // 完全結束後若使用者沒有拖選，就全選整條網址（與 Safari／Chrome 一致）。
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
