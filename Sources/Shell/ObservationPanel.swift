import AppKit
import Browser
import SwiftUI

/// 只存狀態；導航邏輯在 `PanelNavigator`。
@Observable
@MainActor
final class ObservationPanelStore {

    /// nil = 還沒有樣本（顯示「等待樣本」，不是 0）。
    private(set) var model: PanelModel?

    private(set) var navigator = PanelNavigator()
    var sortMode: PanelSortMode = .cpu

    /// 同步耗時（毫秒），不含 SwiftUI 延後的求值與繪製；完整的看 `lastSettledMilliseconds`。
    private(set) var lastUpdateMilliseconds: Double = 0

    /// 由 tick 到主執行緒再次空閒的時間。
    private(set) var lastSettledMilliseconds: Double = 0

    var onClose: (() -> Void)?
    /// 雙擊分頁時觸發。
    var onSelectTab: ((UUID) -> Void)?

    var visibleRows: [PanelRow] {
        model?.ranked(by: sortMode) ?? []
    }

    func apply(_ snapshot: ObservationFeed.Snapshot) {
        let merged = PanelModel.build(resources: snapshot.resources,
                                      network: snapshot.network,
                                      at: snapshot.sampledAt)
        model = merged
        if let merged {
            // 分頁被關掉時，正在看的那一層要退回總覽。
            // **用 `openTabIDs` 而不是 `rows` 的 id**：`rows` 會保留已關閉分頁的流量。
            navigator.reconcile(existingTabIDs: merged.openTabIDs)
        }
    }

    func noteUpdateDuration(_ milliseconds: Double) {
        lastUpdateMilliseconds = milliseconds
    }

    func noteSettledDuration(_ milliseconds: Double) {
        lastSettledMilliseconds = milliseconds
    }

    func panelOpened() {
        navigator.panelOpened()
    }

    // MARK: - 互動

    func openOrigins(tabID: UUID) {
        navigator.openOrigins(tabID: tabID)
    }

    func openOrigin(_ origin: String, tabID: UUID) {
        navigator.openOrigin(origin, tabID: tabID)
    }

    func back() {
        navigator.back()
    }

    var focusedRow: PanelRow? {
        navigator.focusedTabID.flatMap { model?.row(id: $0) }
    }

    /// 只有在 `.origin` 層才有。
    var focusedOrigin: OriginTotal? {
        guard let name = navigator.focusedOrigin,
              let row = focusedRow else { return nil }
        return row.origins.first { $0.origin == name }
    }
}

// MARK: - 外觀

/// 右側 inspector 的內容，純呈現。
struct ObservationPanelContent: View {

    @Bindable var store: ObservationPanelStore

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    detailContent
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 標頭

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                if store.navigator.canGoBack {
                    Button {
                        store.back()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("返回")
                }

                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Button {
                    store.onClose?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help("關閉用量面板（⌘⇧E）")
            }

            // 排序只在總覽有意義。
            if isOverview {
                Picker("", selection: $store.sortMode) {
                    ForEach(PanelSortMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    /// 主機名（去埠）；取不到就原樣顯示。
    private static func displayHost(_ origin: String) -> String {
        let host = URLSanitizer.host(origin)
        return host.isEmpty ? origin : host
    }

    private var title: String {
        switch store.navigator.level {
        case .overview:
            return "用量"
        case .origins:
            return store.focusedRow.map { "來源 · \($0.title)" } ?? "來源"
        case .origin(_, let origin):
            return Self.displayHost(origin)
        }
    }

    private var isOverview: Bool {
        if case .overview = store.navigator.level { return true }
        return false
    }

    // MARK: 內容

    @ViewBuilder
    private var detailContent: some View {
        switch store.navigator.level {
        case .overview:
            overview
        case .origins:
            originList
        case .origin:
            originDetail
        }
    }

    @ViewBuilder
    private var overview: some View {
        if let model = store.model {
            totalsLine(model)
            if !model.isConsistent {
                warningLine("歸因不一致：分頁加總 ≠ 總量，排行與總量至少有一個是錯的")
            }
            if let totals = model.totals, totals.droppedEvents > 0 || totals.sequenceGaps > 0 {
                warningLine("事件環有丟失：丟棄 \(totals.droppedEvents)、跳號 \(totals.sequenceGaps)（排行只是最後幾條）")
            }
            ForEach(Array(store.visibleRows.enumerated()), id: \.element.id) { index, row in
                tabRow(row, rank: index + 1)
                Divider().padding(.leading, 10)
            }
            if store.visibleRows.isEmpty {
                emptyLine("還沒有分頁")
            }
        } else {
            emptyLine("等待第一個樣本…")
        }
    }

    private func totalsLine(_ model: PanelModel) -> some View {
        HStack(spacing: 6) {
            if let totals = model.totals {
                Text("合計 \(formatByteCount(totals.bytes))")
                Text("·")
                Text("\(totals.requests) 條")
                if totals.unknownByteRequests > 0 {
                    Text("·")
                    Text("\(totals.unknownByteRequests) 條未知大小").foregroundStyle(.orange)
                }
            } else {
                Text("網路：—")
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func warningLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.orange)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
    }

    // MARK: 排行的一行

    private func tabRow(_ row: PanelRow, rank: Int) -> some View {
        let peak = store.model?.peak(for: store.sortMode)
        let value = metricValue(row)
        let share = (peak ?? 0) > 0 ? (value ?? 0) / (peak ?? 1) : 0

        return HStack(alignment: .center, spacing: 8) {
            Text("\(rank)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 14, alignment: .trailing)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title.isEmpty ? "(無標題)" : row.title)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    if row.isOpen {
                        stateBadge(row)
                    } else {
                        Text("已關閉")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    if row.isShared {
                        Text("共用")
                            .font(.system(size: 9))
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    Text(secondaryText(row))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 3) {
                // 用明確的語意色而不是 `.primary`：`NSHostingView` 判斷的外觀不一定跟隨外層的深色外觀。
                Text(metricText(row))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(row.state == .stale
                                     ? Color(nsColor: .secondaryLabelColor)
                                     : Color(nsColor: .labelColor))
                ZStack(alignment: .trailing) {
                    Capsule().fill(Color(nsColor: .quaternaryLabelColor).opacity(0.5))
                    Capsule()
                        .fill(row.state == .stale ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: max(2, 56 * min(max(share, 0), 1)))
                }
                .frame(width: 56, height: 3)
            }
            .frame(width: 78, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            // 已關閉的分頁仍然可以進去看它下載了什麼。
            store.openOrigins(tabID: row.id)
        }
        .onTapGesture(count: 2) {
            guard row.isOpen else { return }
            store.onSelectTab?(row.id)
        }
        .help(helpText(row))
    }

    private func helpText(_ row: PanelRow) -> String {
        if row.state == .hibernated {
            return "休眠中：沒有 renderer。切到這個分頁時才會重新載入"
        }
        return row.isOpen ? "點一下看來源；雙擊切到這個分頁"
                          : "這個分頁已關閉，只保留它的網路記帳"
    }

    @ViewBuilder
    private func stateBadge(_ row: PanelRow) -> some View {
        switch row.state {
        case .ok:
            EmptyView()
        case .pending:
            Text("等待")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        case .stale:
            Text("已停止")
                .font(.system(size: 9))
                .foregroundStyle(.orange)
        case .hibernated:
            Text("休眠中")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
    }

    /// 跟著排序模式換。
    private func secondaryText(_ row: PanelRow) -> String {
        row.secondaryValue(for: store.sortMode)
    }

    private func metricValue(_ row: PanelRow) -> Double? {
        switch store.sortMode {
        case .cpu: return row.cpuPercent
        case .memory: return row.footprintBytes.map { Double($0) }
        case .network: return row.networkBytes.map { Double($0) }
        }
    }

    /// `—` 代表量不到，**永遠不是 0**。
    private func metricText(_ row: PanelRow) -> String {
        row.displayValue(for: store.sortMode)
    }

    // MARK: 來源清單

    @ViewBuilder
    private var originList: some View {
        if let row = store.focusedRow {
            HStack(spacing: 6) {
                Text(row.title.isEmpty ? "(無標題)" : row.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text(row.networkBytes.map { formatByteCount($0) } ?? "—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            if row.origins.isEmpty {
                emptyLine(row.networkBytes == nil ? "這一頁沒有網路事件" : "沒有來源資料")
            } else {
                ForEach(row.origins, id: \.origin) { origin in
                    originRow(origin, tabID: row.id, total: row.networkBytes)
                    Divider().padding(.leading, 10)
                }
            }

            if row.hiddenOriginCount > 0 {
                HStack(spacing: 6) {
                    Text("其他 \(row.hiddenOriginCount) 個來源")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatByteCount(row.restBytes))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
        } else {
            emptyLine("這個分頁已經關閉")
        }
    }

    private func originRow(_ origin: OriginTotal, tabID: UUID, total: UInt64?) -> some View {
        let share = (total ?? 0) > 0 ? Double(origin.bytes) / Double(total ?? 1) : nil
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.displayHost(origin.origin))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    if origin.isThirdParty {
                        Text("第三方")
                            .font(.system(size: 9))
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    Text("\(origin.requestCount) 條")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    if let share {
                        Text(String(format: "%.0f%%", share * 100))
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            Text(formatByteCount(origin.bytes))
                .font(.system(size: 11, design: .monospaced))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            store.openOrigin(origin.origin, tabID: tabID)
        }
    }

    // MARK: 單一來源

    @ViewBuilder
    private var originDetail: some View {
        if let row = store.focusedRow, let name = store.navigator.focusedOrigin {
            let origin = store.focusedOrigin
            VStack(alignment: .leading, spacing: 10) {
                Text(Self.displayHost(name))
                    .font(.system(size: 13, weight: .semibold))
                    .textSelection(.enabled)

                if let origin {
                    detailRow("傳輸", formatByteCount(origin.bytes))
                    detailRow("請求", "\(origin.requestCount) 條")
                    detailRow("佔這個分頁", shareText(origin.bytes, of: row.networkBytes))
                    detailRow("關係", origin.isThirdParty ? "第三方" : "第一方")
                } else {
                    // 排行榜以外的來源只剩「其他」的合計，不要顯示 0。
                    Text("這個來源已經不在前 \(ObservationFeed.originsInPanel) 名，數字只剩在「其他」的合計裡。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                Text(row.title.isEmpty ? "(無標題)" : row.title)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        } else {
            emptyLine("這個分頁已經關閉")
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func shareText(_ bytes: UInt64, of total: UInt64?) -> String {
        guard let total, total > 0 else { return "—" }
        return String(format: "%.1f%%", Double(bytes) / Double(total) * 100)
    }

    // MARK: 底部：升級階梯

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ForEach(ObservabilityLevel.allCases, id: \.self) { level in
                    HStack(spacing: 3) {
                        Circle()
                            .fill(level == ObservabilityLevel.current ? Color.accentColor : Color.secondary.opacity(0.35))
                            .frame(width: 4, height: 4)
                        Text(level.label)
                            .font(.system(size: 9))
                            .foregroundStyle(level == ObservabilityLevel.current ? .primary : .secondary)
                    }
                }
                Spacer(minLength: 4)
                Text("更新 " + String(format: "%.1fms", store.lastUpdateMilliseconds))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Text(ObservabilityLevel.current.detail + " · 下一級：" + nextLevelDetail)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .lineLimit(2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var nextLevelDetail: String {
        let all = ObservabilityLevel.allCases
        guard let index = all.firstIndex(of: ObservabilityLevel.current),
              all.indices.contains(index + 1) else {
            return "已是最高級"
        }
        return all[index + 1].detail
    }
}

// MARK: - AppKit 容器

/// 右側 inspector 的容器，寬度由 `BrowserRootView` 決定（把內容區推窄）。
/// **`acceptsFirstResponder` 保持 false**：開面板不可以搶走頁面的焦點。
@MainActor
final class ObservationPanelView: NSView {

    static let width: CGFloat = 320

    private let store: ObservationPanelStore
    private let hosting: NSHostingView<ObservationPanelContent>
    private let separator = NSView()

    init(store: ObservationPanelStore) {
        self.store = store
        self.hosting = NSHostingView(rootView: ObservationPanelContent(store: store))
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        hosting.autoresizingMask = [.width, .height]
        // **一定要手動把外觀傳下去**：`NSHostingView` 不會自動跟隨外層，深色模式下會變成深色字壓深色底。
        hosting.appearance = NSApp.effectiveAppearance
        addSubview(hosting)

        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        addSubview(separator)

        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    override var acceptsFirstResponder: Bool { false }

    /// init 時還沒有視窗的外觀，加入視窗之後要再同步一次。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hosting.appearance = effectiveAppearance
    }

    var debugAppearance: String {
        "panel=\(effectiveAppearance.name.rawValue) hosting=\(hosting.effectiveAppearance.name.rawValue)"
    }

    override func layout() {
        super.layout()
        hosting.frame = bounds
        separator.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        // 跟隨系統切換深／淺色。
        hosting.appearance = effectiveAppearance
    }
}
