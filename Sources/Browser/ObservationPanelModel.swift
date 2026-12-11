import Foundation

public enum PanelSortMode: String, CaseIterable, Sendable, Equatable {
    case cpu
    case memory
    case network

    public var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "記憶體"
        case .network: return "網路"
        }
    }
}

/// 可觀測性的三個級別。
public enum ObservabilityLevel: String, CaseIterable, Sendable, Equatable {
    case sampling
    case trace
    case symbols

    public var label: String {
        switch self {
        case .sampling: return "L1 取樣"
        case .trace: return "L2 trace"
        case .symbols: return "L3 符號"
        }
    }

    public var detail: String {
        switch self {
        case .sampling: return "1Hz 進程與網路"
        case .trace: return "5 秒 Perfetto"
        case .symbols: return "追到 Chromium 原始碼"
        }
    }

    /// 現在真的做得到的那一級。
    public static let current: ObservabilityLevel = .sampling
}

/// 面板上的一行（一個分頁）。合併時**不補 0**：沒有資料就是 `nil`（顯示 `—`）。
public struct PanelRow: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String

    // 三個 nil 各有不同意思，UI 必須分開顯示：
    public let cpuPercent: Double?      // nil = 未量到（pending/stale）
    public let footprintBytes: UInt64?  // nil = 未量到
    public let networkBytes: UInt64?    // nil = 這頁沒有網路事件（不是 0）

    public let requestCount: Int?
    public let thirdPartyShare: Double?
    public let state: MeasurementState
    public let isShared: Bool
    public let processCount: Int

    /// `false` = 分頁已關閉，只保留流量令總量對得上，不可以點進去。
    public let isOpen: Bool

    /// 按 bytes 由大到小排序。
    public let origins: [OriginTotal]
    public let hiddenOriginCount: Int
    /// 沒有列出的來源的 bytes 合計（有名 + 被上限擠掉的）。
    public let restBytes: UInt64

    /// nil = 這個分頁沒有量到 bytes。
    public func share(ofOrigin bytes: UInt64) -> Double? {
        guard let total = networkBytes, total > 0 else { return nil }
        return Double(bytes) / Double(total)
    }
}

extension PanelRow {

    /// 主要數字的顯示字串：量不到顯示 `—`，量到 0 顯示 `0`。
    public func displayValue(for mode: PanelSortMode,
                             byteFormatter: (UInt64) -> String = formatByteCount) -> String {
        switch mode {
        case .cpu:
            guard let cpu = cpuPercent else { return missingValue }
            return String(format: "%.1f%%", cpu)
        case .memory:
            guard let bytes = footprintBytes else { return missingValue }
            return byteFormatter(bytes)
        case .network:
            guard let bytes = networkBytes else { return missingValue }
            return byteFormatter(bytes)
        }
    }

    /// 休眠寫「休眠」而不是 `—`：`—` 代表應該量得到但量不到。
    private var missingValue: String {
        state == .hibernated ? "休眠" : "—"
    }

    /// 次要資訊，跟著排序模式換。
    public func secondaryValue(for mode: PanelSortMode,
                               byteFormatter: (UInt64) -> String = formatByteCount) -> String {
        var parts: [String] = []
        switch mode {
        case .cpu:
            parts.append(footprintBytes.map { byteFormatter($0) } ?? "記憶體 —")
            parts.append(networkBytes.map { "\(byteFormatter($0))／\(requestCount ?? 0) 條" } ?? "網路 —")
        case .memory:
            parts.append(cpuPercent.map { String(format: "%.1f%%", $0) } ?? "CPU —")
            parts.append(networkBytes.map { "\(byteFormatter($0))／\(requestCount ?? 0) 條" } ?? "網路 —")
        case .network:
            parts.append(cpuPercent.map { String(format: "%.1f%%", $0) } ?? "CPU —")
            parts.append(footprintBytes.map { byteFormatter($0) } ?? "記憶體 —")
        }
        return parts.joined(separator: " · ")
    }
}

public struct PanelTotals: Sendable, Equatable {
    public let bytes: UInt64
    public let requests: Int
    /// 環滿丟棄的事件數。不是 0，排行就只是「最後幾條」。
    public let droppedEvents: Int
    public let sequenceGaps: Int
    public let unknownByteRequests: Int
    public let slowest: [SlowResource]
}

public struct PanelModel: Sendable, Equatable {
    public let rows: [PanelRow]
    public let unattributed: UnattributedResource?
    public let totals: PanelTotals?
    /// 資源歸因的不變式。false 代表排行與總量至少有一個是錯的。
    public let resourceConsistent: Bool
    /// 網路歸因的不變式。
    public let networkConsistent: Bool
    public let builtAt: Date

    public var isConsistent: Bool { resourceConsistent && networkConsistent }

    public var openTabIDs: Set<UUID> {
        Set(rows.filter(\.isOpen).map(\.id))
    }

    /// 未量到的一律排最後，不當成 0。
    public func ranked(by mode: PanelSortMode) -> [PanelRow] {
        switch mode {
        case .cpu:
            return rows.sorted { lhs, rhs in
                let left = lhs.cpuPercent ?? -1
                let right = rhs.cpuPercent ?? -1
                if left != right { return left > right }
                return (lhs.footprintBytes ?? 0) > (rhs.footprintBytes ?? 0)
            }
        case .memory:
            return rows.sorted { lhs, rhs in
                let left = lhs.footprintBytes ?? 0
                let right = rhs.footprintBytes ?? 0
                if left != right { return left > right }
                return (lhs.cpuPercent ?? -1) > (rhs.cpuPercent ?? -1)
            }
        case .network:
            return rows.sorted { lhs, rhs in
                let left = lhs.networkBytes ?? 0
                let right = rhs.networkBytes ?? 0
                if left != right { return left > right }
                return (lhs.requestCount ?? 0) > (rhs.requestCount ?? 0)
            }
        }
    }

    /// 最大值，用來把長條圖正規化。nil = 全部未量到。
    public func peak(for mode: PanelSortMode) -> Double? {
        let values: [Double] = rows.compactMap { row in
            switch mode {
            case .cpu: return row.cpuPercent
            case .memory: return row.footprintBytes.map { Double($0) }
            case .network: return row.networkBytes.map { Double($0) }
            }
        }
        return values.max()
    }

    public func row(id: UUID) -> PanelRow? {
        rows.first { $0.id == id }
    }

    /// 合併兩份報告，以資源報告為主；兩邊都是 nil 時回 nil。
    /// 只出現在網路報告的分頁仍然列出，標記為已關閉，令加總等於總量。
    public static func build(resources: ResourceReport?,
                             network: NetworkReport?,
                             at date: Date = Date()) -> PanelModel? {
        guard resources != nil || network != nil else { return nil }

        var networkByTab: [UUID: TabNetwork] = [:]
        for tab in network?.tabs ?? [] {
            networkByTab[tab.id] = tab
        }

        var rows: [PanelRow] = []
        var seen = Set<UUID>()

        for tab in resources?.tabs ?? [] {
            let net = networkByTab[tab.id]
            rows.append(PanelRow(
                id: tab.id,
                title: tab.title,
                cpuPercent: tab.cpuPercent,
                footprintBytes: tab.footprintBytes,
                networkBytes: net?.bytes,
                requestCount: net?.requestCount,
                thirdPartyShare: net?.thirdPartyShare,
                state: tab.state,
                isShared: tab.isShared,
                processCount: tab.processCount,
                isOpen: true,
                origins: net?.origins ?? [],
                hiddenOriginCount: net?.hiddenOriginCount ?? 0,
                restBytes: (net?.otherOriginBytes ?? 0) + (net?.overflowBytes ?? 0)
            ))
            seen.insert(tab.id)
        }

        for tab in network?.rankedByBytes() ?? [] where !seen.contains(tab.id) {
            rows.append(PanelRow(
                id: tab.id,
                title: tab.title,
                cpuPercent: nil,
                footprintBytes: nil,
                networkBytes: tab.bytes,
                requestCount: tab.requestCount,
                thirdPartyShare: tab.thirdPartyShare,
                state: .pending,
                isShared: false,
                processCount: 0,
                isOpen: false,
                origins: tab.origins,
                hiddenOriginCount: tab.hiddenOriginCount,
                restBytes: tab.otherOriginBytes + tab.overflowBytes
            ))
        }

        let totals = network.map {
            PanelTotals(bytes: $0.totalBytes,
                        requests: $0.totalRequests,
                        droppedEvents: $0.droppedEvents,
                        sequenceGaps: $0.sequenceGaps,
                        unknownByteRequests: $0.unknownByteRequests,
                        slowest: $0.slowest)
        }

        return PanelModel(rows: rows,
                          unattributed: resources?.unattributed,
                          totals: totals,
                          resourceConsistent: resources?.isConsistent ?? false,
                          networkConsistent: network?.isConsistent ?? false,
                          builtAt: date)
    }
}

/// 面板的三層導航：總覽 → 分頁的來源清單 → 單一來源。
public struct PanelNavigator: Sendable, Equatable {

    public enum Level: Sendable, Equatable {
        case overview
        case origins(tabID: UUID)
        case origin(tabID: UUID, origin: String)
    }

    public private(set) var level: Level = .overview

    /// 由面板開啟起算的互動次數（開面板 = 1）。
    public private(set) var interactionCount = 0

    public init() {}

    public var canGoBack: Bool {
        if case .overview = level { return false }
        return true
    }

    public var focusedOrigin: String? {
        if case let .origin(_, origin) = level { return origin }
        return nil
    }

    public var focusedTabID: UUID? {
        switch level {
        case .overview: return nil
        case let .origins(tabID): return tabID
        case let .origin(tabID, _): return tabID
        }
    }

    /// 殼層每次真的顯示面板時呼叫。
    public mutating func panelOpened() {
        level = .overview
        interactionCount = 1
    }

    public mutating func openOrigins(tabID: UUID) {
        level = .origins(tabID: tabID)
        interactionCount += 1
    }

    public mutating func openOrigin(_ origin: String, tabID: UUID) {
        level = .origin(tabID: tabID, origin: origin)
        interactionCount += 1
    }

    /// 在 overview 時不動。
    public mutating func back() {
        switch level {
        case .overview:
            break
        case .origins:
            level = .overview
        case let .origin(tabID, _):
            level = .origins(tabID: tabID)
        }
    }

    /// 回到總覽。**不清 `interactionCount`**：它記錄的是點擊次數，不是層數。
    public mutating func resetToOverview() {
        level = .overview
    }

    /// 正在看的分頁已經不存在就回到總覽；回傳是否真的重置了。
    @discardableResult
    public mutating func reconcile(existingTabIDs: Set<UUID>) -> Bool {
        guard let tabID = focusedTabID, !existingTabIDs.contains(tabID) else {
            return false
        }
        level = .overview
        return true
    }
}
