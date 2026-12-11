import Foundation

/// 網路用量的顯示。記憶體用 `formatBytes`：它只有 MB，會把幾 KB 印成「0.0 MB」。
public func formatByteCount(_ bytes: UInt64) -> String {
    switch bytes {
    case 0..<1024:
        return "\(bytes) B"
    case 1024..<1_048_576:
        return String(format: "%.1f KB", Double(bytes) / 1024)
    case 1_048_576..<1_073_741_824:
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    default:
        return String(format: "%.2f GB", Double(bytes) / 1_073_741_824)
    }
}

/// 我們自己的分類，不是 CEF 的。
public enum ResourceType: String, CaseIterable, Sendable, Equatable {
    case document, css, script, image, font, xhr, media, other

    /// 由 `cef_resource_type_t` 的原值映射（見 `vendor/cef/include/internal/cef_types.h`，編號固定）。
    public init(cefRawValue: Int32) {
        switch cefRawValue {
        case 0, 1:
            self = .document        // RT_MAIN_FRAME / RT_SUB_FRAME
        case 2:
            self = .css             // RT_STYLESHEET
        case 3, 9, 10, 15:
            self = .script          // RT_SCRIPT / worker / shared worker / service worker
        case 4, 12:
            self = .image           // RT_IMAGE / RT_FAVICON
        case 5:
            self = .font            // RT_FONT_RESOURCE
        case 8:
            self = .media           // RT_MEDIA
        case 13:
            self = .xhr             // RT_XHR
        default:
            self = .other           // sub_resource / object / prefetch / ping …
        }
    }
}

/// 一條已歸因、已消毒的請求。
public struct ResourceEvent: Sendable, Equatable {
    /// nil = 沒有對應的分頁（已關閉、prefetch、service worker）。
    public let tabID: UUID?
    public let browserID: Int
    public let type: ResourceType
    /// 已去掉 query 與 fragment。
    public let url: String
    /// `scheme://host[:port]`。
    public let origin: String
    public let host: String
    public let firstParty: String
    /// nil = 未知，**不是 0**（快取命中才是 0）。
    public let transferBytes: Int64?
    public let durationMS: Double
    /// 由開始載入到收到回應標頭。nil = 沒有標頭（快取、失敗）。
    public let ttfbMS: Double?
    public let httpStatus: Int
    public let isThirdParty: Bool
    /// 原始網址被引擎緩衝截斷。
    public let urlTruncated: Bool
    /// 引擎端的單調序號，用來偵測漏掉的事件。
    public let sequence: Int64

    public init(sequence: Int64 = 0,
                browserID: Int,
                rawType: Int32,
                url rawURL: String,
                firstParty: String,
                transferBytes: Int64,
                durationMS: Double,
                ttfbMS: Double? = nil,
                httpStatus: Int,
                urlTruncated: Bool,
                tabID: UUID?) {
        self.tabID = tabID
        self.browserID = browserID
        self.type = ResourceType(cefRawValue: rawType)
        self.url = URLSanitizer.sanitize(rawURL)
        self.origin = URLSanitizer.origin(rawURL)
        self.host = URLSanitizer.host(rawURL)
        self.firstParty = firstParty
        self.transferBytes = transferBytes < 0 ? nil : transferBytes
        self.durationMS = durationMS
        self.ttfbMS = ttfbMS
        self.httpStatus = httpStatus
        self.isThirdParty = !SiteRelation.isSameSite(firstParty: firstParty, request: rawURL)
        self.urlTruncated = urlTruncated
        self.sequence = sequence
    }
}

public struct OriginTotal: Sendable, Equatable {
    public let origin: String
    public let bytes: UInt64
    public let requestCount: Int
    public let isThirdParty: Bool
}

public struct SlowResource: Sendable, Equatable {
    public let url: String
    public let type: ResourceType
    public let durationMS: Double
    /// nil = 未知。
    public let bytes: Int64?
    public let tabTitle: String
    public let httpStatus: Int
    /// nil = 沒有標頭。
    public let ttfbMS: Double?
}

public struct TabNetwork: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let bytes: UInt64
    public let requestCount: Int
    public let thirdPartyBytes: UInt64
    public let thirdPartyRequestCount: Int
    /// 不知道 bytes 的請求數。不是 0 就代表 `bytes` 只是下限。
    public let unknownByteRequests: Int
    public let bytesByType: [ResourceType: UInt64]
    /// 按 bytes 由大到小排序；數目由 `report(originsPerTab:)` 決定。
    public let origins: [OriginTotal]
    /// 有名但沒有列出的來源的 bytes 合計。
    /// 不變式：`origins + otherOriginBytes + overflowBytes == bytes`。
    public let otherOriginBytes: UInt64
    /// 超出來源數上限的部分：只有總量，沒有名字。
    public let overflowBytes: UInt64
    /// 沒有列出的來源數（含被上限擠掉的）。
    public let hiddenOriginCount: Int

    /// nil = 沒有量到 bytes（不是 0%）。
    public var thirdPartyShare: Double? {
        guard bytes > 0 else { return nil }
        return Double(thirdPartyBytes) / Double(bytes)
    }
}

public struct NetworkReport: Sendable {
    public let tabs: [TabNetwork]
    /// 全部已知 bytes，不含未知的請求。
    public let totalBytes: UInt64
    public let attributedBytes: UInt64
    public let unattributedBytes: UInt64
    public let totalRequests: Int
    public let unattributedRequests: Int
    public let unknownByteRequests: Int
    public let bytesByType: [ResourceType: UInt64]
    /// 環滿而丟棄的事件數。不是 0，排行就只是「最後幾條」。
    public let droppedEvents: Int
    public let cancelledRequests: Int
    /// 序號跳號的總數，與 `droppedEvents` 互相印證。
    public let sequenceGaps: Int
    public let truncatedURLs: Int
    public let slowest: [SlowResource]

    /// 不變式：分頁加總 ＋ 未歸屬 ＝ 總量。
    public var isConsistent: Bool {
        attributedBytes + unattributedBytes == totalBytes
    }

    public func rankedByBytes() -> [TabNetwork] {
        tabs.sorted { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            return lhs.requestCount > rhs.requestCount
        }
    }

    /// 把來源清單截短到 `limit` 個，並重新計算「其他來源」，令加總不變式仍然成立。
    public func limited(toOrigins limit: Int) -> NetworkReport {
        let shown = max(limit, 1)
        let trimmed = tabs.map { tab -> TabNetwork in
            guard tab.origins.count > shown else { return tab }
            let dropped = tab.origins.dropFirst(shown)
            return TabNetwork(
                id: tab.id,
                title: tab.title,
                bytes: tab.bytes,
                requestCount: tab.requestCount,
                thirdPartyBytes: tab.thirdPartyBytes,
                thirdPartyRequestCount: tab.thirdPartyRequestCount,
                unknownByteRequests: tab.unknownByteRequests,
                bytesByType: tab.bytesByType,
                origins: Array(tab.origins.prefix(shown)),
                otherOriginBytes: tab.otherOriginBytes
                    + dropped.reduce(UInt64(0)) { $0 + $1.bytes },
                overflowBytes: tab.overflowBytes,
                hiddenOriginCount: tab.hiddenOriginCount
            )
        }
        return NetworkReport(tabs: trimmed,
                             totalBytes: totalBytes,
                             attributedBytes: attributedBytes,
                             unattributedBytes: unattributedBytes,
                             totalRequests: totalRequests,
                             unattributedRequests: unattributedRequests,
                             unknownByteRequests: unknownByteRequests,
                             bytesByType: bytesByType,
                             droppedEvents: droppedEvents,
                             cancelledRequests: cancelledRequests,
                             sequenceGaps: sequenceGaps,
                             truncatedURLs: truncatedURLs,
                             slowest: slowest)
    }
}

/// 把事件聚合成每個分頁／每個來源的用量。純值型別，可以跨執行緒傳遞快照。
public struct NetworkLedger: Sendable {

    /// 每個分頁最多記幾個來源：數量由遠端決定，不設上限會令記憶體失控。不影響總量。
    public static let maxOriginsPerTab = 64

    public static let originsInReport = 5

    /// 慢資源候選的保留數。
    public static let slowestCandidates = 24

    public static let slowestInReport = 5

    private struct OriginAccumulator {
        var bytes: UInt64 = 0
        var requests: Int = 0
        var isThirdParty = false
    }

    private struct TabAccumulator {
        var bytes: UInt64 = 0
        var requests: Int = 0
        var unknownByteRequests = 0
        var thirdPartyBytes: UInt64 = 0
        var thirdPartyRequestCount = 0
        var bytesByType: [ResourceType: UInt64] = [:]
        var origins: [String: OriginAccumulator] = [:]
        /// 超出上限的來源：不留名字。
        var overflowBytes: UInt64 = 0
        var overflowRequests = 0
    }

    private struct SlowCandidate {
        let url: String
        let type: ResourceType
        let durationMS: Double
        let bytes: Int64?
        let tabID: UUID?
        let httpStatus: Int
        let ttfbMS: Double?
    }

    private var tabs: [UUID: TabAccumulator] = [:]
    /// 分頁的出現順序，令報告次序穩定。
    private var order: [UUID] = []
    private var unattributedBytes: UInt64 = 0
    private var unattributedRequests = 0
    private var totalBytes: UInt64 = 0
    private var totalRequests = 0
    private var unknownByteRequests = 0
    private var bytesByType: [ResourceType: UInt64] = [:]
    private var droppedEvents = 0
    private var cancelledRequests = 0
    private var truncatedURLs = 0
    private var sequenceGaps = 0
    private var lastSequence: Int64?
    private var slowest: [SlowCandidate] = []

    public static let failedRequestsPerTab = 50

    /// 最近的失敗請求（4xx／5xx／0）。不參與 `isConsistent`。
    private var failures = PerTabRing<FailedRequestEntry>(capacity: NetworkLedger.failedRequestsPerTab)

    public init() {}

    /// 由舊到新。
    public func failedRequests(for tabID: UUID) -> [FailedRequestEntry] {
        failures.entries(for: tabID)
    }

    public mutating func clearFailedRequests(for tabID: UUID) {
        failures.clear(for: tabID)
    }

    /// 同步引擎的累計計數器：**絕對值，不是增量**，重複呼叫不會出錯。
    public mutating func noteEngineCounters(dropped: Int, cancelled: Int) {
        droppedEvents = max(droppedEvents, dropped)
        cancelledRequests = max(cancelledRequests, cancelled)
    }

    public mutating func ingest(_ events: [ResourceEvent]) {
        for event in events {
            // 序號單調遞增，跳號代表有事件被擠掉。
            if let last = lastSequence {
                if event.sequence > last + 1 {
                    sequenceGaps += Int(event.sequence - last - 1)
                }
                if event.sequence > last {
                    lastSequence = event.sequence
                }
            } else {
                lastSequence = event.sequence
            }
        }

        for event in events {
            ingestOne(event)
        }
    }

    private mutating func ingestOne(_ event: ResourceEvent) {
        let bytes = UInt64(max(event.transferBytes ?? 0, 0))
        totalRequests += 1
        totalBytes += bytes
        if event.transferBytes == nil {
            unknownByteRequests += 1
        }
        bytesByType[event.type, default: 0] += bytes
        if event.urlTruncated {
            truncatedURLs += 1
        }
        if event.durationMS > 0 || event.type == .document || event.type == .xhr {
            insertSlowCandidate(event)
        }

        if let tabID = event.tabID, FailedRequestEntry.isFailure(httpStatus: event.httpStatus) {
            failures.append(FailedRequestEntry(url: event.url,
                                               type: event.type.rawValue,
                                               httpStatus: event.httpStatus,
                                               durationMS: event.durationMS),
                            for: tabID)
        }

        guard let tabID = event.tabID else {
            unattributedBytes += bytes
            unattributedRequests += 1
            return
        }
        if tabs[tabID] == nil {
            tabs[tabID] = TabAccumulator()
            order.append(tabID)
        }
        var tab = tabs[tabID] ?? TabAccumulator()
        tab.bytes += bytes
        tab.requests += 1
        if event.transferBytes == nil {
            tab.unknownByteRequests += 1
        }
        tab.bytesByType[event.type, default: 0] += bytes
        if event.isThirdParty {
            tab.thirdPartyBytes += bytes
            tab.thirdPartyRequestCount += 1
        }
        if var origin = tab.origins[event.origin] {
            origin.bytes += bytes
            origin.requests += 1
            origin.isThirdParty = origin.isThirdParty || event.isThirdParty
            tab.origins[event.origin] = origin
        } else if tab.origins.count < Self.maxOriginsPerTab {
            tab.origins[event.origin] = OriginAccumulator(bytes: bytes,
                                                          requests: 1,
                                                          isThirdParty: event.isThirdParty)
        } else if let victim = tab.origins.min(by: { $0.value.bytes < $1.value.bytes }),
                  victim.value.bytes < bytes {
            // 滿了：把現存最小的擠進「其他」桶，令保留下來的是最大的而不是最先出現的。
            tab.overflowBytes += victim.value.bytes
            tab.overflowRequests += victim.value.requests
            tab.origins.removeValue(forKey: victim.key)
            tab.origins[event.origin] = OriginAccumulator(bytes: bytes,
                                                          requests: 1,
                                                          isThirdParty: event.isThirdParty)
        } else {
            tab.overflowBytes += bytes
            tab.overflowRequests += 1
        }
        tabs[tabID] = tab
    }

    private mutating func insertSlowCandidate(_ event: ResourceEvent) {
        slowest.append(SlowCandidate(url: event.url,
                                     type: event.type,
                                     durationMS: event.durationMS,
                                     bytes: event.transferBytes,
                                     tabID: event.tabID,
                                     httpStatus: event.httpStatus,
                                     ttfbMS: event.ttfbMS))
        if slowest.count > Self.slowestCandidates * 2 {
            slowest.sort { $0.durationMS > $1.durationMS }
            slowest.removeLast(slowest.count - Self.slowestCandidates)
        }
    }

    /// 加總不變式對任何 `originsPerTab` 都成立：`origins + otherOriginBytes + overflowBytes == bytes`。
    public func report(titles: [UUID: String],
                       originsPerTab: Int = NetworkLedger.originsInReport) -> NetworkReport {
        let shownOrigins = max(originsPerTab, 1)
        var rows: [TabNetwork] = []
        var attributed: UInt64 = 0

        for tabID in order {
            guard let tab = tabs[tabID] else { continue }
            attributed += tab.bytes
            let origins = tab.origins
                .map { OriginTotal(origin: $0.key,
                                   bytes: $0.value.bytes,
                                   requestCount: $0.value.requests,
                                   isThirdParty: $0.value.isThirdParty) }
                .sorted { lhs, rhs in
                    if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
                    return lhs.origin < rhs.origin
                }
            let hidden = max(0, origins.count - shownOrigins)
                + (tab.overflowRequests > 0 ? 1 : 0)
            rows.append(TabNetwork(
                id: tabID,
                title: titles[tabID] ?? "(已關閉的分頁)",
                bytes: tab.bytes,
                requestCount: tab.requests,
                thirdPartyBytes: tab.thirdPartyBytes,
                thirdPartyRequestCount: tab.thirdPartyRequestCount,
                unknownByteRequests: tab.unknownByteRequests,
                bytesByType: tab.bytesByType,
                origins: Array(origins.prefix(shownOrigins)),
                otherOriginBytes: origins
                    .dropFirst(shownOrigins)
                    .reduce(UInt64(0)) { $0 + $1.bytes },
                overflowBytes: tab.overflowBytes,
                hiddenOriginCount: hidden
            ))
        }

        let topSlow = slowest
            .sorted { $0.durationMS > $1.durationMS }
            .prefix(Self.slowestInReport)
            .map { candidate in
                SlowResource(url: candidate.url,
                             type: candidate.type,
                             durationMS: candidate.durationMS,
                             bytes: candidate.bytes,
                             tabTitle: candidate.tabID.flatMap { titles[$0] } ?? "(未歸屬)",
                             httpStatus: candidate.httpStatus,
                             ttfbMS: candidate.ttfbMS)
            }

        return NetworkReport(
            tabs: rows,
            totalBytes: totalBytes,
            attributedBytes: attributed,
            unattributedBytes: unattributedBytes,
            totalRequests: totalRequests,
            unattributedRequests: unattributedRequests,
            unknownByteRequests: unknownByteRequests,
            bytesByType: bytesByType,
            droppedEvents: droppedEvents,
            cancelledRequests: cancelledRequests,
            sequenceGaps: sequenceGaps,
            truncatedURLs: truncatedURLs,
            slowest: Array(topSlow)
        )
    }
}
