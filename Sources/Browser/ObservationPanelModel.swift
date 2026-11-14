import Foundation

/// 面板的排序方式。
///
/// 為什麼只有三種：這三種對應三個不同的問題 ——「邊個食 CPU」、「邊個食記憶體」、
/// 「邊個食網路」。加第四種（例如「第三方佔比」）會令排序變成一條可以任意定義的
/// 光譜，而每一種都要解釋。需要更多，就等真的需要的時候再加。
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

/// 可觀測性的三個級別（SPEC §6.2）。
///
/// **寫進 UI 是刻意的**：使用者（包括我）看到數字時，要同時知道這個數字
/// 是哪一級量出來的、下一級能回答什麼。只寫在文件裡，就等於只有寫的人知道。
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

    /// 現在真的做得到的那一級。改變它之前，先改變事實。
    public static let current: ObservabilityLevel = .sampling
}

/// 面板上的一行（一個分頁）。
///
/// 與 `TabResource`／`TabNetwork` 的關係：這一層是「合併後的視圖資料」，
/// 只為顯示而存在，不含任何聚合邏輯。合併時**不補 0** ——
/// 一個沒有網路事件的分頁，`networkBytes` 是 `nil`（顯示 `—`），不是 0。
public struct PanelRow: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String

    // 以下三個的 nil 各有不同意思，UI 必須分開顯示：
    public let cpuPercent: Double?      // nil = 未量到（pending/stale）
    public let footprintBytes: UInt64?  // nil = 未量到
    public let networkBytes: UInt64?    // nil = 這頁沒有網路事件（不是 0）

    public let requestCount: Int?
    public let thirdPartyShare: Double?
    public let state: MeasurementState
    public let isShared: Bool
    public let processCount: Int

    /// 這個分頁還開著嗎？
    ///
    /// 網路記帳會保留已關閉分頁的流量（總量要對得上，而且「關掉之後才發現
    /// 它下載了 3MB」是有用的資訊）。但**它已經不是一個可以點進去的分頁** ——
    /// 把它當成開著，會令面板停在一個不存在的來源清單，按「返回」也不知去哪。
    public let isOpen: Bool

    /// 已按 bytes 由大到小排序的來源（面板取 12 個，多過匯出的 5 個）。
    public let origins: [OriginTotal]
    /// 沒有列出的來源數。
    public let hiddenOriginCount: Int
    /// 沒有列出的來源的 bytes 合計（有名 + 被上限擠掉的）。
    public let restBytes: UInt64

    /// 單一來源的 bytes 佔這個分頁的比例。nil = 這個分頁沒有量到 bytes。
    public func share(ofOrigin bytes: UInt64) -> Double? {
        guard let total = networkBytes, total > 0 else { return nil }
        return Double(bytes) / Double(total)
    }
}

extension PanelRow {

    /// 主要數字的顯示字串。
    ///
    /// **放在這裡而不是 SwiftUI 裡**，因為「量不到顯示 `—`、量到 0 顯示 `0`」
    /// 是規則，不是畫法。寫在 view 裡的話，診斷只能斷言資料是 nil，
    /// 卻斷言不到畫面有沒有把 nil 印成 0 —— 而後者才是使用者看到的東西。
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

    /// 量不到時顯示甚麼。
    ///
    /// 休眠分頁寫「休眠」而不是 `—`：`—` 在面板上的意思是「應該量得到但
    /// 量不到」（握手未完成、renderer 死了），而休眠是**预期之内**。
    /// 兩者用同一個符號，之後查泄漏時會見到一堆假故障。
    private var missingValue: String {
        state == .hibernated ? "休眠" : "—"
    }

    /// 次要資訊（跟著排序模式換）。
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

/// 面板的網路總量。與 `TabNetwork` 分開，因為面板要顯示的「總量」是
/// 一次快照的屬性，不是某個分頁的。
public struct PanelTotals: Sendable, Equatable {
    public let bytes: UInt64
    public let requests: Int
    /// 環滿丟棄的事件數。不是 0，排行就只是「最後幾條」。
    public let droppedEvents: Int
    public let sequenceGaps: Int
    public let unknownByteRequests: Int
    public let slowest: [SlowResource]
}

/// 面板的一份完整快照。
public struct PanelModel: Sendable, Equatable {
    public let rows: [PanelRow]
    public let unattributed: UnattributedResource?
    public let totals: PanelTotals?
    /// 資源歸因的不變式（C1）。false 代表排行與總量至少有一個是錯的。
    public let resourceConsistent: Bool
    /// 網路歸因的不變式（C2）。
    public let networkConsistent: Bool
    public let builtAt: Date

    public var isConsistent: Bool { resourceConsistent && networkConsistent }

    /// 仍然開著的分頁。導航用它判斷「正在看的分頁還在不在」。
    public var openTabIDs: Set<UUID> {
        Set(rows.filter(\.isOpen).map(\.id))
    }

    /// 按指定模式排序。**未量到的一律排最後**，不是當成 0 排在前面。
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

    /// 排序後的最大值，用來把長條圖正規化。nil 代表「這一個模式全部未量到」。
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

    /// 把兩份報告合併成面板資料。兩邊都可以是 nil（第一次 tick 之前）。
    ///
    /// 分頁以**資源報告**為主（它涵蓋所有 tab），網路報告只是補充。
    ///
    /// 只出現在網路報告、沒有資源資料的分頁**仍然要顯示**，但標記為「已關閉」：
    /// 它是關掉之後才結算完的流量。藏起來會令「每行加總 ≠ 總量」，
    /// 而那個差額沒有任何地方解釋得了。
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

/// 面板的三層導航。
///
/// 「3 次點擊到單一來源」的定義寫死在這裡，不靠記憶：
/// **第 1 次 `⌘⇧E`（開面板）→ 第 2 次點分頁 → 第 3 次點來源。**
/// `interactionCount` 由殼層在開啟面板時加一，進入 origin 時應該等於 3。
///
/// 為什麼要有一個獨立狀態機而不是讓 SwiftUI 用 `@State` 自己管：
/// 三層的返回、分頁被關掉之後要回到哪一層、診斷要斷言「第幾層」——
/// 這些都是邏輯，不是畫面。放在這裡可以用單元測試鎖住。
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

    /// 目前在看的來源（只有在 `.origin` 才有）。
    public var focusedOrigin: String? {
        if case let .origin(_, origin) = level { return origin }
        return nil
    }

    /// 目前在看的來源清單屬於哪個分頁。
    public var focusedTabID: UUID? {
        switch level {
        case .overview: return nil
        case let .origins(tabID): return tabID
        case let .origin(tabID, _): return tabID
        }
    }

    /// 面板被開啟。殼層每次真的顯示面板時呼叫。
    public mutating func panelOpened() {
        level = .overview
        interactionCount = 1
    }

    /// 點一個分頁 → 來源清單。
    public mutating func openOrigins(tabID: UUID) {
        level = .origins(tabID: tabID)
        interactionCount += 1
    }

    /// 點一個來源 → 單一來源。
    public mutating func openOrigin(_ origin: String, tabID: UUID) {
        level = .origin(tabID: tabID, origin: origin)
        interactionCount += 1
    }

    /// 返回上一層。在 overview 時不動（呼叫端應該先判斷 `canGoBack`）。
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

    /// 分頁被關掉／資料換了一輪時回到總覽。
    ///
    /// **不清 `interactionCount`**：它記錄的是「這一個人點了幾次」，
    /// 不是「畫面上有幾層」。清掉的話，診斷就再也說不出「3 次點擊」。
    public mutating func resetToOverview() {
        level = .overview
    }

    /// 若目前在看的分頁已經不存在（被關掉），回到總覽。
    /// 回傳是否真的重置了 —— 診斷用它斷言「不會顯示一個已死的分頁」。
    @discardableResult
    public mutating func reconcile(existingTabIDs: Set<UUID>) -> Bool {
        guard let tabID = focusedTabID, !existingTabIDs.contains(tabID) else {
            return false
        }
        level = .overview
        return true
    }
}
