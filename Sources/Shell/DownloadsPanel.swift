import AppKit
import Browser
import SwiftUI

/// 只存狀態與回呼；取消的處理在 `TabStore`。
@Observable
@MainActor
final class DownloadsPanelStore {

    private(set) var items: [Download] = []

    var onCancel: ((UInt32) -> Void)?
    var onReveal: ((UInt32) -> Void)?
    var onClearFinished: (() -> Void)?
    var onClose: (() -> Void)?

    var activeCount: Int {
        items.filter { !$0.phase.isTerminal }.count
    }

    var hasFinished: Bool {
        items.contains { $0.phase.isTerminal }
    }

    func apply(_ items: [Download]) {
        self.items = items
    }
}

// MARK: - SwiftUI 內容

private struct DownloadsPanelContent: View {

    let store: DownloadsPanelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if store.items.isEmpty {
                empty
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(store.items) { item in
                            DownloadRow(item: item, store: store)
                            if item.id != store.items.last?.id {
                                Divider().opacity(0.4)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("下載")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(nsColor: .labelColor))
            if store.activeCount > 0 {
                Text("\(store.activeCount) 項進行中")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
            Spacer()
            if store.hasFinished {
                Button("清除已結束") {
                    store.onClearFinished?()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
            }
            Button {
                store.onClose?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("收起下載面板")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var empty: some View {
        Text("沒有下載")
            .font(.system(size: 11))
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
    }
}

private struct DownloadRow: View {

    let item: Download
    let store: DownloadsPanelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(item.filename)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                trailing
            }
            Text(item.detailText)
                .font(.system(size: 11))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .lineLimit(1)
            progress
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    /// 總大小未知時畫「不確定」動畫，而不是 0%。
    @ViewBuilder
    private var progress: some View {
        if item.phase == .inProgress {
            if let fraction = item.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if item.phase.isTerminal {
            Button {
                store.onReveal?(item.id)
            } label: {
                Image(systemName: "magnifyingglass.circle")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .help(item.phase == .completed ? "在 Finder 顯示" : "在 Finder 顯示下載資料夾")
        } else {
            Button {
                store.onCancel?(item.id)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .disabled(item.phase == .cancelling)
            .help("取消下載")
        }
    }
}

// MARK: - 宿主視圖

/// 右下角的浮層，**不改變 `contentContainer` 的尺寸**，否則 CEF 會重新排版頁面。
@MainActor
final class DownloadsPanelView: NSView {

    static let width: CGFloat = 320
    static let height: CGFloat = 200
    static let inset: CGFloat = 12

    private let store: DownloadsPanelStore
    private let hosting: NSHostingView<DownloadsPanelContent>

    init(store: DownloadsPanelStore) {
        self.store = store
        self.hosting = NSHostingView(rootView: DownloadsPanelContent(store: store))
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -2)

        hosting.autoresizingMask = [.width, .height]
        // `NSHostingView` 不會自動跟隨外層的外觀（見 `ObservationPanelView`）。
        hosting.appearance = NSApp.effectiveAppearance
        addSubview(hosting)

        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var acceptsFirstResponder: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hosting.appearance = effectiveAppearance
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        hosting.appearance = effectiveAppearance
    }

    func present() {
        isHidden = false
    }

    func dismiss() {
        isHidden = true
    }

    var isPresenting: Bool { !isHidden }
}
