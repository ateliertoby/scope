import Foundation

/// 網路用量的顯示。
///
/// **不要用 `formatBytes`（那個是給記憶體用的）**：它只有 MB，一位小數，
/// 所以 1.2 KB 會印成「0.0 MB」—— 而 0.0 看起來就是「沒有流量」。
/// 記憶體動輒幾百 MB，網路卻常常是幾 KB，兩者需要不同的刻度。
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

/// 資源類型（我們自己的分類，不是 CEF 的）。
public enum ResourceType: String, CaseIterable, Sendable, Equatable {
    case document, css, script, image, font, xhr, media, other

    /// 由 CEF 的 `cef_resource_type_t` 原值映射。
    ///
    /// 那些數字來自 `vendor/cef/include/internal/cef_types.h`，文件明言「與
    /// Chromium 的 `ResourceType` 一致、不可重新編號」，所以硬編碼是安全的；
    /// 但**一定要有測試** —— 映射寫錯的話所有東西都會變成 `other`，
    /// 而畫面上看起來完全正常（「其他：82%」不會讓人起疑）。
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
    /// nil = 沒有對應的分頁（關掉的分頁、prefetch、service worker 的請求）。
    public let tabID: UUID?
    public let browserID: Int
    public let type: ResourceType
    /// 已去掉 query 與 fragment。
    public let url: String
    /// `scheme://host[:port]`。
    public let origin: String
    public let host: String
    public let firstParty: String
    /// nil = 不知道收到多少 bytes。**不是 0** —— 快取命中才是 0。
    public let transferBytes: Int64?
    public let durationMS: Double
    /// 由開始載入到收到回應標頭。nil = 沒有標頭（快取、失敗）。
    ///
    /// 與 `durationMS` 分開是必要的：主文件的 `durationMS` 幾乎等於整頁載入時間，
    /// 只看它會把「伺服器慢」與「頁面大／連線擠」混為一談。
    public let ttfbMS: Double?
    public let httpStatus: Int
    public let isThirdParty: Bool
    /// 原始網址被引擎緩衝截斷。顯示時要標出來，否則「最慢的一條」可能看不完整。
    public let urlTruncated: Bool
    /// 引擎端的單調序號（測試可省略）。用來偵測排空時漏掉事件。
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

/// 一個來源（scheme://host[:port]）的用量。
public struct OriginTotal: Sendable, Equatable {
    public let origin: String
    public let bytes: UInt64
    public let requestCount: Int
    public let isThirdParty: Bool
}

/// 一條耗時特別長的資源。
public struct SlowResource: Sendable, Equatable {
    public let url: String
    public let type: ResourceType
    public let durationMS: Double
    /// nil = 不知道。
    public let bytes: Int64?
    public let tabTitle: String
    public let httpStatus: Int
    /// 收到回應標頭的時間。nil = 沒有標頭。
    public let ttfbMS: Double?
}

/// 一個分頁的網路用量。
public struct TabNetwork: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let bytes: UInt64
    public let requestCount: Int
    public let thirdPartyBytes: UInt64
    public let thirdPartyRequestCount: Int
    /// 不知道 bytes 的請求數。有它就代表 `bytes` 是下限，不是總量。
    public let unknownByteRequests: Int
    public let bytesByType: [ResourceType: UInt64]
    /// 已按 bytes 由大到小排序，只保留前 `NetworkLedger.originsInReport` 個。
    public let origins: [OriginTotal]
    /// 有名但沒有列出的來源（第 6 名之後）的 bytes 合計。
    ///
    /// 有它，報告才檢查得動自己的加總：
    /// `origins + otherOriginBytes + overflowBytes == bytes`。
    /// 少了這個欄位，「只顯示前 5 名」與「有來源沒被算」在畫面上長得一樣。
    public let otherOriginBytes: UInt64
    /// 超出「每個分頁最多記幾個來源」上限的部分：只有總量，沒有名字。
    public let overflowBytes: UInt64
    /// 沒有列出的來源數（含被上限擠掉的）。
    public let hiddenOriginCount: Int

    /// 第三方佔比。nil = 完全沒有量到 bytes（不是 0%）。
    public var thirdPartyShare: Double? {
        guard bytes > 0 else { return nil }
        return Double(thirdPartyBytes) / Double(bytes)
    }
}

/// 一次網路記帳的完整結果。
public struct NetworkReport: Sendable {
    public let tabs: [TabNetwork]
    /// 全部已知 bytes（不含「不知道」的那些）。
    public let totalBytes: UInt64
    public let attributedBytes: UInt64
    public let unattributedBytes: UInt64
    public let totalRequests: Int
    public let unattributedRequests: Int
    public let unknownByteRequests: Int
    public let bytesByType: [ResourceType: UInt64]
    /// 環滿而丟棄的事件數。不是 0，排行榜就只是「最後幾條」。
    public let droppedEvents: Int
    public let cancelledRequests: Int
    /// 排空時序號跳號的總數。與 `droppedEvents` 互相印證。
    public let sequenceGaps: Int
    public let truncatedURLs: Int
    public let slowest: [SlowResource]

    /// 歸因有沒有漏或重複。與 C1 的 `isConsistent` 同一個思路：
    /// 分頁加總必須等於總量，否則排行或總量至少有一個是錯的，而兩者都不會報錯。
    public var isConsistent: Bool {
        attributedBytes + unattributedBytes == totalBytes
    }

    public func rankedByBytes() -> [TabNetwork] {
        tabs.sorted { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            return lhs.requestCount > rhs.requestCount
        }
    }

    /// 把每個分頁的來源清單截短到 `limit` 個，並**重新計算**「其他來源」。
    ///
    /// 為什麼要重新計算而不是直接 `prefix`：`origins + otherOriginBytes +
    /// overflowBytes == bytes` 是報告的自檢等式。只截斷不清算，等式就會
    /// 靜靜失效 —— 而「總量對不上」是這份報告裡最不應該發生的事。
    ///
    /// 面板要 12 個來源（看得出「這頁在跟誰說話」），匯出只要 5 個
    /// （計劃 §3 寫死）。兩者共用同一份 ledger，所以要有這一步。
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

/// 把一串事件聚合成「每個分頁／每個來源」的用量。
///
/// 純值型別（struct）：`ingest` 是 mutating，`report` 是唯讀。這令它可以
/// 在背景佇列累積、在主執行緒讀一份快照，而不需要鎖 —— 與 C1 的
/// `ResourceAttribution` 一樣，全部可以脫離 CEF 測試。
public struct NetworkLedger: Sendable {

    /// 每個分頁最多記幾個來源。超出的進「其他來源」桶。
    ///
    /// 為什麼要有上限：來源數量由遠端決定（追蹤站可以輕易用幾百個子網域）。
    /// 沒有限制的話，記憶體用量就被廣告商控制。上限不影響總量，只影響
    /// 排行能顯示多細。
    public static let maxOriginsPerTab = 64

    /// 報告裡每個分頁顯示幾個來源。
    public static let originsInReport = 5

    /// 保留幾條慢資源候選（報告只取前 5）。
    public static let slowestCandidates = 24

    /// 報告裡列幾條最慢的。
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
        /// 超出上限的來源：只留 bytes 與請求數，不留名字。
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
    /// 分頁的出現順序。字典無序，報告要保持穩定（否則每次輸出的排名會跳）。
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

    /// 每個分頁最多保留幾條失敗請求（M4 M2，給 bridge 的 `/active/errors`）。
    public static let failedRequestsPerTab = 50

    /// 每個分頁最近的失敗請求（4xx／5xx／0）。與總量無關，不參與 `isConsistent`。
    private var failures = PerTabRing<FailedRequestEntry>(capacity: NetworkLedger.failedRequestsPerTab)

    public init() {}

    /// 某個分頁最近的失敗請求（由舊到新，最多 `failedRequestsPerTab` 條）。
    public func failedRequests(for tabID: UUID) -> [FailedRequestEntry] {
        failures.entries(for: tabID)
    }

    /// 分頁關閉或導航開始時丟掉它的失敗請求。
    public mutating func clearFailedRequests(for tabID: UUID) {
        failures.clear(for: tabID)
    }

    /// 同步引擎那邊的累計計數器（**絕對值，不是增量**）。
    ///
    /// 用絕對值而不是「這次多丟了幾條」：增量要呼叫端自己記住上次的數字，
    /// 而呼叫端一旦漏了或多做一次（例如每隔一秒排空，但中途有一次失敗），
    /// 數字就會靜靜偏掉。取 max 是幂等的，重複呼叫不會出事。
    public mutating func noteEngineCounters(dropped: Int, cancelled: Int) {
        droppedEvents = max(droppedEvents, dropped)
        cancelledRequests = max(cancelledRequests, cancelled)
    }

    public mutating func ingest(_ events: [ResourceEvent]) {
        for event in events {
            // 時序檢查：序號由引擎單調發出，跳號代表有事件在環裡被擠掉。
            // 這與 `droppedEvents` 是兩個獨立的證據，兩邊都印出來才可以對得上。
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
            // 滿了，而且新來源比現存最小的還大 → 把最小的擠進「其他」桶。
            //
            // 為什麼不是「新來的自己進桶」：那樣保留下來的是**最先出現**的 64 個，
            // 而排行榜的價值在於「最大的幾個是誰」。第一版就是這樣，於是
            // 「其他來源」裡可能裝著全頁最大的那個 —— 數字加起來對，但最有用的
            // 那一條被藏在沒有名字的桶裡。（測試抓到，2026-11-03。）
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

    /// 產生報告。
    ///
    /// `originsPerTab` 預設是匯出用的 5；面板會要多一點（12）才看得出來
    /// 「這頁在跟誰說話」。**加總不變式對任何 N 都成立**：
    /// `origins + otherOriginBytes + overflowBytes == bytes`，
    /// 所以拉高 N 只是把「其他」桶拆細，不會改變任何總量。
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
