import AppKit
import SwiftUI

/// 命令面板的視窗。兩個覆寫都是必要的：
///  - `canBecomeKey`：borderless 視窗預設**不能**成為 key window，不改就打不到字。
///  - `sendEvent`：方向鍵／Enter／Esc 要在 field editor 之前攔下，SwiftUI 的 `onKeyPress` 收不到。
@MainActor
final class PalettePanel: NSPanel {

    var onMove: ((Int) -> Void)?
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            // 輸入法組字中（有 marked text），Enter 與方向鍵是選字，不是執行命令。
            if let editor = firstResponder as? NSTextView, editor.hasMarkedText() {
                super.sendEvent(event)
                return
            }

            switch event.keyCode {
            case 53:            // esc
                onCancel?()
                return
            case 126:           // ↑
                onMove?(-1)
                return
            case 125:           // ↓
                onMove?(1)
                return
            case 36, 76:        // return / keypad enter
                onCommit?()
                return
            default:
                break
            }
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor
final class CommandPaletteController: NSObject, NSWindowDelegate {

    private let model = PaletteModel()
    private let provider: () -> [CommandItem]
    private var panel: PalettePanel?
    private var lastParent: NSWindow?

    /// 面板收起之後要做的事（把鍵盤焦點交回頁面），否則焦點會留在已經 orderOut 的視窗上。
    var onHide: (() -> Void)?

    private static let panelSize = NSSize(width: 620, height: 372)

    init(provider: @escaping () -> [CommandItem],
         urlCommand: @escaping (String) -> CommandItem? = { _ in nil }) {
        self.provider = provider
        super.init()
        model.urlCommand = urlCommand
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle(relativeTo parent: NSWindow?) {
        if isVisible {
            hide()
        } else {
            show(relativeTo: parent)
        }
    }

    func show(relativeTo parent: NSWindow?) {
        lastParent = parent
        model.load(provider())

        let panel = panel ?? makePanel()
        self.panel = panel

        position(panel, relativeTo: parent)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        // 面板本來就沒開時不可以呼叫 `onHide`，否則會重複搶焦點。
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        onHide?()
    }

    // MARK: - 建立

    private func makePanel() -> PalettePanel {
        let panel = PalettePanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .modalPanel
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        panel.isMovable = false
        panel.delegate = self

        panel.onMove = { [weak self] delta in
            self?.model.moveSelection(by: delta)
        }
        panel.onCommit = { [weak self] in
            self?.runSelected()
        }
        panel.onCancel = { [weak self] in
            self?.hide()
        }

        let root = PaletteView(model: model) { [weak self] item in
            self?.run(item)
        }
        let hosting = NSHostingView(rootView: root)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(origin: .zero, size: Self.panelSize))
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
        panel.contentView = container

        return panel
    }

    private func position(_ panel: NSPanel, relativeTo parent: NSWindow?) {
        guard let parent else {
            panel.center()
            return
        }
        let parentFrame = parent.frame
        let size = Self.panelSize
        var origin = NSPoint(
            x: parentFrame.midX - size.width / 2,
            y: parentFrame.maxY - size.height - 150
        )

        if let screen = parent.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    // MARK: - 執行

    private func runSelected() {
        guard let item = model.selectedItem else {
            hide()
            return
        }
        run(item)
    }

    private func run(_ item: CommandItem) {
        hide()
        item.perform()
    }

    // MARK: - 診斷

    /// 使用者見到的那一份（依顯示順序），不是 `items` 或 `filtered`。
    var debugItems: [(id: String, title: String, subtitle: String?)] {
        model.visibleItems.map { (id: $0.id, title: $0.title, subtitle: $0.subtitle) }
    }

    func debugSetQuery(_ text: String) {
        model.query = text
    }

    /// 等於按下 Enter。
    func debugRunFirst() {
        guard let item = model.visibleItems.first else { return }
        run(item)
    }

    // MARK: - NSWindowDelegate

    /// 點了面板以外的地方就關閉。
    func windowDidResignKey(_ notification: Notification) {
        hide()
    }
}
