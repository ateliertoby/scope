import Foundation

/// 一份可以離開這個 app 的觀測報告。
///
/// 1. **量不到 ≠ 0**：`nil` 在 Markdown 印 `—`、在 JSON 是 `null`。
/// 2. 加總等式與丟棄事件數都寫進報告，令它可以自檢。
/// 3. **網址只出現消毒後的版本**；`privacyIssues()` 再獨立掃一次渲染結果。
public struct ReportDocument: Sendable {

    public struct Metadata: Sendable {
        public let generatedAt: Date
        /// `CEF_VERSION`（編譯時寫死）。
        public let engine: String
        /// 最後一次 tick − 第一次 tick。
        public let samplingSeconds: Double
        public let samples: Int
        public let level: ObservabilityLevel

        public init(generatedAt: Date,
                    engine: String,
                    samplingSeconds: Double,
                    samples: Int,
                    level: ObservabilityLevel = .sampling) {
            self.generatedAt = generatedAt
            self.engine = engine
            self.samplingSeconds = samplingSeconds
            self.samples = samples
            self.level = level
        }
    }

    /// 一個分頁的網路用量。不叫 `TabNetwork`，免得遮蔽 `Browser.TabNetwork`。
    public struct NetworkUsage: Sendable, Equatable {
        public let bytes: UInt64
        public let requestCount: Int
        public let thirdPartyBytes: UInt64
        public let unknownByteRequests: Int
        public let bytesByType: [ResourceType: UInt64]
        public let origins: [OriginTotal]
        public let otherOriginBytes: UInt64
        public let overflowBytes: UInt64
        public let hiddenOriginCount: Int

        /// nil = 沒有量到 bytes（不是 0%）。
        public var thirdPartyShare: Double? {
            guard bytes > 0 else { return nil }
            return Double(thirdPartyBytes) / Double(bytes)
        }

        /// 不變式：來源加總等於這個分頁的 bytes。
        public var isConsistent: Bool {
            origins.reduce(UInt64(0)) { $0 + $1.bytes } + otherOriginBytes + overflowBytes == bytes
        }
    }

    /// CPU 中位數與樣本數。瞬時值會被剛載入完的尖峰支配。
    public struct CPUSummary: Sendable, Equatable {
        public let medianPercent: Double?
        public let samples: Int

        public init(medianPercent: Double?, samples: Int) {
            self.medianPercent = medianPercent
            self.samples = samples
        }
    }

    public struct Tab: Sendable, Identifiable, Equatable {
        public let id: UUID
        /// 1 開始，與面板的次序一致。
        public let index: Int
        public let title: String
        public let state: MeasurementState
        /// 匯出時還開著嗎。已關閉的分頁仍然列出。
        public let isOpen: Bool
        public let isShared: Bool
        public let processCount: Int
        public let cpuPercent: Double?
        public let footprintBytes: UInt64?
        /// 最近 60 個樣本的中位數。`nil` = 樣本不足（不是 0）。
        public let cpuMedian60s: Double?
        public let cpuSamples: Int
        public let network: NetworkUsage?

        /// `nil` 永遠是 `—`，不是 `0`。
        public func cpuText() -> String {
            cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—"
        }

        public func footprintText() -> String {
            footprintBytes.map { formatByteCount($0) } ?? "—"
        }

        public func bytesText() -> String {
            network.map { formatByteCount($0.bytes) } ?? "—"
        }

        public func requestsText() -> String {
            network.map { String($0.requestCount) } ?? "—"
        }

        public func thirdPartyText() -> String {
            guard let share = network?.thirdPartyShare else { return "—" }
            return String(format: "%.1f%%", share * 100)
        }
    }

    /// 不屬於任何分頁的記憶體。
    public struct Unattributed: Sendable, Equatable {
        public let rendererPIDs: [Int32]
        public let rendererBytes: UInt64
        public let gpuBytes: UInt64
        public let networkBytes: UInt64
        public let storageBytes: UInt64
    }

    public struct Network: Sendable, Equatable {
        public let totalBytes: UInt64
        public let attributedBytes: UInt64
        public let unattributedBytes: UInt64
        public let totalRequests: Int
        public let unattributedRequests: Int
        public let unknownByteRequests: Int
        public let bytesByType: [ResourceType: UInt64]
        public let droppedEvents: Int
        public let cancelledRequests: Int
        public let sequenceGaps: Int
        public let truncatedURLs: Int

        public var isConsistent: Bool {
            attributedBytes + unattributedBytes == totalBytes
        }

        /// 有事件被丟棄、跳號或網址被截斷：報告不完整。
        public var wasTruncated: Bool {
            droppedEvents > 0 || sequenceGaps > 0 || truncatedURLs > 0
        }
    }

    public let metadata: Metadata
    public let tabs: [Tab]
    public let unattributed: Unattributed
    /// 全部 renderer 的記憶體（含未歸屬）。
    public let allRendererBytes: UInt64
    public let attributedRendererBytes: UInt64
    public let network: Network
    public let slowest: [SlowResource]
    /// Scope 自己（browser process）的 footprint。nil = 沒量。
    public let browserFootprintBytes: UInt64?

    // MARK: - 建構

    /// 以 `resources` 為主。只在網路報告出現的分頁標成 `isOpen: false`。
    public static func build(resources: ResourceReport,
                             network: NetworkReport,
                             metadata: Metadata,
                             browserFootprintBytes: UInt64? = nil,
                             cpuSummaries: [UUID: CPUSummary] = [:]) -> ReportDocument {
        var networkByID: [UUID: Browser.TabNetwork] = [:]
        for row in network.tabs {
            networkByID[row.id] = row
        }

        var tabs: [Tab] = []
        for (offset, tab) in resources.tabs.enumerated() {
            tabs.append(makeTab(id: tab.id,
                                index: offset + 1,
                                title: tab.title,
                                state: tab.state,
                                isOpen: true,
                                isShared: tab.isShared,
                                processCount: tab.processCount,
                                cpuPercent: tab.cpuPercent,
                                footprintBytes: tab.footprintBytes,
                                cpuSummary: cpuSummaries[tab.id],
                                networkRow: networkByID[tab.id]))
        }

        let known = Set(resources.tabs.map(\.id))
        for row in network.tabs where !known.contains(row.id) {
            tabs.append(makeTab(id: row.id,
                                index: tabs.count + 1,
                                title: row.title,
                                state: .pending,
                                isOpen: false,
                                isShared: false,
                                processCount: 0,
                                cpuPercent: nil,
                                footprintBytes: nil,
                                cpuSummary: nil,
                                networkRow: row))
        }

        return ReportDocument(
            metadata: metadata,
            tabs: tabs,
            unattributed: Unattributed(rendererPIDs: resources.unattributed.rendererPIDs,
                                       rendererBytes: resources.unattributed.rendererBytes,
                                       gpuBytes: resources.unattributed.gpuBytes,
                                       networkBytes: resources.unattributed.networkBytes,
                                       storageBytes: resources.unattributed.storageBytes),
            allRendererBytes: resources.allRendererBytes,
            attributedRendererBytes: resources.attributedRendererBytes,
            network: Network(totalBytes: network.totalBytes,
                             attributedBytes: network.attributedBytes,
                             unattributedBytes: network.unattributedBytes,
                             totalRequests: network.totalRequests,
                             unattributedRequests: network.unattributedRequests,
                             unknownByteRequests: network.unknownByteRequests,
                             bytesByType: network.bytesByType,
                             droppedEvents: network.droppedEvents,
                             cancelledRequests: network.cancelledRequests,
                             sequenceGaps: network.sequenceGaps,
                             truncatedURLs: network.truncatedURLs),
            slowest: network.slowest,
            browserFootprintBytes: browserFootprintBytes
        )
    }

    private static func makeTab(id: UUID,
                                index: Int,
                                title: String,
                                state: MeasurementState,
                                isOpen: Bool,
                                isShared: Bool,
                                processCount: Int,
                                cpuPercent: Double?,
                                footprintBytes: UInt64?,
                                cpuSummary: CPUSummary?,
                                networkRow: Browser.TabNetwork?) -> Tab {
        let net = networkRow.map { row in
            NetworkUsage(bytes: row.bytes,
                       requestCount: row.requestCount,
                       thirdPartyBytes: row.thirdPartyBytes,
                       unknownByteRequests: row.unknownByteRequests,
                       bytesByType: row.bytesByType,
                       origins: row.origins,
                       otherOriginBytes: row.otherOriginBytes,
                       overflowBytes: row.overflowBytes,
                       hiddenOriginCount: row.hiddenOriginCount)
        }
        return Tab(id: id, index: index, title: title, state: state,
                   isOpen: isOpen, isShared: isShared, processCount: processCount,
                   cpuPercent: cpuPercent, footprintBytes: footprintBytes,
                   cpuMedian60s: cpuSummary?.medianPercent,
                   cpuSamples: cpuSummary?.samples ?? 0,
                   network: net)
    }
}

// MARK: - Markdown

extension ReportDocument {

    /// 表格格轉義。分頁標題是網頁給的任意字串，一個 `|` 就會令整行錯位。
    static func cell(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    public func markdown() -> String {
        var out: [String] = []

        out.append("# Scope 用量報告")
        out.append("")
        out.append("| 項目 | 值 |")
        out.append("|---|---|")
        out.append("| 產生時間 | \(Self.cell(Self.dateText(metadata.generatedAt))) |")
        out.append("| 引擎 | \(Self.cell("CEF \(metadata.engine)")) |")
        out.append("| 取樣 | 1 Hz，累計 \(String(format: "%.1f", metadata.samplingSeconds)) 秒（\(metadata.samples) 個樣本） |")
        out.append("| 觀測級別 | \(Self.cell(metadata.level.label)) —— \(Self.cell(metadata.level.detail)) |")
        out.append("| 歸因一致 | \(network.isConsistent ? "是" : "**否**")"
                   + "（已歸因 \(formatByteCount(network.attributedBytes))"
                   + " + 未歸屬 \(formatByteCount(network.unattributedBytes))"
                   + " = 總量 \(formatByteCount(network.totalBytes))） |")
        out.append("| renderer 記憶體 | 全部 \(formatByteCount(allRendererBytes))"
                   + "（已歸因 \(formatByteCount(attributedRendererBytes))"
                   + " + 未歸屬 \(formatByteCount(unattributed.rendererBytes))） |")
        out.append("")

        out.append("> `—` 代表**量不到**（握手未完成或 renderer 已死），不是 0。")
        out.append("> 狀態 `ok` = 有新鮮樣本；`pending` = 還沒有樣本；`stale` = 曾經有、現在沒有。")
        out.append("> 網址一律去掉 query 與 fragment（報告會離開這部機器）。")
        out.append("")

        out.append("## 分頁（\(tabs.count) 個）")
        out.append("")
        out.append("| # | 分頁 | CPU | 記憶體 | 網路 | 請求 | 第三方 | 狀態 |")
        out.append("|--:|---|--:|--:|--:|--:|--:|---|")
        for tab in tabs {
            var name = tab.title
            if !tab.isOpen { name += "（已關閉）" }
            if tab.isShared { name += "（共用進程）" }
            out.append("| \(tab.index) | \(Self.cell(name)) | \(tab.cpuText()) | "
                       + "\(tab.footprintText()) | \(tab.bytesText()) | \(tab.requestsText()) | "
                       + "\(tab.thirdPartyText()) | \(tab.state.rawValue) |")
        }
        out.append("| | **合計** | | \(formatByteCount(attributedRendererBytes)) | "
                   + "\(formatByteCount(network.totalBytes)) | \(network.totalRequests) | "
                   + "\(network.totalBytes > 0 ? String(format: "%.1f%%", Double(totalThirdPartyBytes) / Double(network.totalBytes) * 100) : "—") | |")
        out.append("")

        let stable = tabs.filter { $0.cpuSamples >= Self.medianSampleFloor }
        if !stable.isEmpty {
            out.append("### 60 秒中位數（對照用）")
            out.append("")
            out.append("| # | 分頁 | CPU 中位數 | 樣本 | 瞬時 |")
            out.append("|--:|---|--:|--:|--:|")
            for tab in stable {
                out.append("| \(tab.index) | \(Self.cell(tab.title)) | "
                           + "\(tab.cpuMedian60s.map { String(format: "%.2f%%", $0) } ?? "—") | "
                           + "\(tab.cpuSamples) | \(tab.cpuText()) |")
            }
            out.append("")
            out.append("> 用中位數而不是瞬時值：瞬時值會被「剛載入完」與「剛好在 GC」支配。"
                       + "樣本少於 \(Self.medianSampleFloor) 個的分頁不列出（5 個樣本的中位數只是其中一個值）。")
            out.append("")
        }

        if !bytesByTypeRows.isEmpty {
            out.append("### 按類型")
            out.append("")
            out.append("| 類型 | bytes | 佔比 |")
            out.append("|---|---:|--:|")
            for row in bytesByTypeRows {
                out.append("| \(row.type.rawValue) | \(formatByteCount(row.bytes)) | "
                           + "\(String(format: "%.1f%%", row.share * 100)) |")
            }
            out.append("")
        }

        out.append("## 未歸因（不屬於任何分頁）")
        out.append("")
        out.append("| 進程 | 記憶體 |")
        out.append("|---|--:|")
        out.append("| 未歸屬 renderer（\(unattributed.rendererPIDs.count) 個："
                   + "\(Self.cell(unattributed.rendererPIDs.map(String.init).joined(separator: ", ")))） | "
                   + "\(formatByteCount(unattributed.rendererBytes)) |")
        out.append("| GPU | \(formatByteCount(unattributed.gpuBytes)) |")
        out.append("| network | \(formatByteCount(unattributed.networkBytes)) |")
        out.append("| storage | \(formatByteCount(unattributed.storageBytes)) |")
        out.append("| browser（Scope 自己） | \(browserFootprintBytes.map { formatByteCount($0) } ?? "—") |")
        out.append("")
        out.append("> tab 的記憶體不等於全部記憶體：GPU 與 browser 自己也在吃，"
                   + "而它們與「哪一個網頁」無關。")
        out.append("")

        let withOrigins = tabs.filter { !($0.network?.origins.isEmpty ?? true) }
        if !withOrigins.isEmpty {
            out.append("## 每個分頁的來源")
            out.append("")
            for tab in withOrigins {
                guard let net = tab.network else { continue }
                out.append("### \(tab.index). \(tab.title)")
                out.append("")
                out.append("| 來源 | bytes | 請求 | 第三方 |")
                out.append("|---|--:|--:|:-:|")
                for origin in net.origins {
                    out.append("| \(Self.cell(origin.origin)) | \(formatByteCount(origin.bytes)) | "
                               + "\(origin.requestCount) | \(origin.isThirdParty ? "是" : "否") |")
                }
                if net.otherOriginBytes > 0 || net.hiddenOriginCount > 0 {
                    out.append("| 其他 \(net.hiddenOriginCount) 個來源 | "
                               + "\(formatByteCount(net.otherOriginBytes)) | — | — |")
                }
                if net.overflowBytes > 0 {
                    out.append("| 超出記錄上限 | \(formatByteCount(net.overflowBytes)) | — | — |")
                }
                out.append("| **小計** | **\(formatByteCount(net.bytes))** | \(net.requestCount) | "
                           + "\(net.thirdPartyShare.map { String(format: "%.1f%%", $0 * 100) } ?? "—") |")
                out.append("")
            }
        }

        if !slowest.isEmpty {
            out.append("## 最慢的 \(slowest.count) 條資源")
            out.append("")
            out.append("| 耗時 | TTFB | 類型 | bytes | 狀態 | 網址 |")
            out.append("|--:|--:|---|--:|--:|---|")
            for slow in slowest {
                out.append("| \(String(format: "%.0fms", slow.durationMS)) | "
                           + "\(slow.ttfbMS.map { String(format: "%.0fms", $0) } ?? "—") | "
                           + "\(slow.type.rawValue) | "
                           + "\(slow.bytes.map { $0 < 0 ? "—" : formatByteCount(UInt64($0)) } ?? "—") | "
                           + "\(slow.httpStatus) | \(Self.cell(slow.url)) |")
            }
            out.append("")
            out.append("> `耗時` 對主文件而言是「整份文件讀完」，`TTFB` 才是「伺服器幾時回應」。"
                       + "兩個數字量的是不同的東西。")
            out.append("")
        }

        out.append("## 記帳健康度")
        out.append("")
        out.append("| 指標 | 值 | 不是 0 代表什麼 |")
        out.append("|---|--:|---|")
        out.append("| 環丟棄事件 | \(network.droppedEvents) | 排行榜只是「最後幾條」 |")
        out.append("| 序號跳號 | \(network.sequenceGaps) | 排空時漏掉事件 |")
        out.append("| 網址被截斷 | \(network.truncatedURLs) | 「最慢那條」看不完整 |")
        out.append("| 取消的請求 | \(network.cancelledRequests) | 使用者或頁面中止（正常） |")
        out.append("| 未知 bytes 的請求 | \(network.unknownByteRequests) | bytes 是下限，不是總量 |")
        out.append("")
        return out.joined(separator: "\n")
    }

    /// 少於這個樣本數就不列中位數。
    static let medianSampleFloor = 10

    private var totalThirdPartyBytes: UInt64 {
        tabs.compactMap(\.network).reduce(UInt64(0)) { $0 + $1.thirdPartyBytes }
    }

    /// 按 bytes 由大到小。
    public var bytesByTypeRows: [(type: ResourceType, bytes: UInt64, share: Double)] {
        let total = network.bytesByType.values.reduce(UInt64(0), +)
        guard total > 0 else { return [] }
        return network.bytesByType
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key.rawValue < rhs.key.rawValue
            }
            .map { (type: $0.key, bytes: $0.value, share: Double($0.value) / Double(total)) }
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.string(from: date)
    }
}

// MARK: - JSON

extension ReportDocument {

    /// 機器可讀版本。`.sortedKeys` 令兩份報告可以 `diff`。分成幾個小函式以免型別檢查逾時。
    public func json() throws -> Data {
        var object: [String: Any] = [:]
        object["schema"] = "scope.observability/1"
        object["generatedAt"] = Self.iso8601(metadata.generatedAt)
        object["engine"] = jsonEngine()
        object["sampling"] = jsonSampling()
        object["tabs"] = tabs.map(jsonTab)
        object["unattributed"] = jsonUnattributed()
        object["renderer"] = jsonRenderer()
        object["network"] = jsonNetworkTotals()
        object["slowest"] = slowest.map(jsonSlowest)
        object["health"] = jsonHealth()
        return try JSONSerialization.data(withJSONObject: object,
                                          options: [.prettyPrinted, .sortedKeys,
                                                    .withoutEscapingSlashes])
    }

    private func jsonEngine() -> [String: Any] {
        var object: [String: Any] = [:]
        object["cef"] = metadata.engine
        object["level"] = metadata.level.rawValue
        object["levelLabel"] = metadata.level.label
        return object
    }

    private func jsonSampling() -> [String: Any] {
        var object: [String: Any] = [:]
        object["hz"] = 1
        object["seconds"] = metadata.samplingSeconds
        object["samples"] = metadata.samples
        return object
    }

    private func jsonUnattributed() -> [String: Any] {
        var object: [String: Any] = [:]
        object["rendererPIDs"] = unattributed.rendererPIDs.map { Int($0) }
        object["rendererBytes"] = Int(unattributed.rendererBytes)
        object["gpuBytes"] = Int(unattributed.gpuBytes)
        object["networkBytes"] = Int(unattributed.networkBytes)
        object["storageBytes"] = Int(unattributed.storageBytes)
        object["browserBytes"] = browserFootprintBytes.map { Int($0) } ?? NSNull()
        return object
    }

    private func jsonRenderer() -> [String: Any] {
        var object: [String: Any] = [:]
        object["allBytes"] = Int(allRendererBytes)
        object["attributedBytes"] = Int(attributedRendererBytes)
        object["consistent"] = attributedRendererBytes + unattributed.rendererBytes == allRendererBytes
        return object
    }

    private func jsonNetworkTotals() -> [String: Any] {
        var object: [String: Any] = [:]
        object["totalBytes"] = Int(network.totalBytes)
        object["attributedBytes"] = Int(network.attributedBytes)
        object["unattributedBytes"] = Int(network.unattributedBytes)
        object["totalRequests"] = network.totalRequests
        object["unattributedRequests"] = network.unattributedRequests
        object["unknownByteRequests"] = network.unknownByteRequests
        object["bytesByType"] = Self.jsonTypeTotals(network.bytesByType)
        object["consistent"] = network.isConsistent
        return object
    }

    private func jsonHealth() -> [String: Any] {
        var object: [String: Any] = [:]
        object["droppedEvents"] = network.droppedEvents
        object["cancelledRequests"] = network.cancelledRequests
        object["sequenceGaps"] = network.sequenceGaps
        object["truncatedURLs"] = network.truncatedURLs
        return object
    }

    private func jsonSlowest(_ slow: SlowResource) -> [String: Any] {
        var object: [String: Any] = [:]
        object["url"] = slow.url
        object["type"] = slow.type.rawValue
        object["durationMS"] = slow.durationMS
        object["ttfbMS"] = slow.ttfbMS ?? NSNull()
        // `bytes < 0` 是未知，不是負數。
        object["bytes"] = (slow.bytes ?? -1) < 0 ? NSNull() : Int(slow.bytes ?? 0)
        object["httpStatus"] = slow.httpStatus
        object["tabTitle"] = slow.tabTitle
        return object
    }

    private static func jsonTypeTotals(_ totals: [ResourceType: UInt64]) -> [String: Int] {
        var object: [String: Int] = [:]
        for (type, bytes) in totals {
            object[type.rawValue] = Int(bytes)
        }
        return object
    }

    private func jsonTab(_ tab: Tab) -> [String: Any] {
        var object: [String: Any] = [:]
        object["id"] = tab.id.uuidString
        object["index"] = tab.index
        object["title"] = tab.title
        object["state"] = tab.state.rawValue
        object["isOpen"] = tab.isOpen
        object["isShared"] = tab.isShared
        object["processCount"] = tab.processCount
        // nil 一定要是 null，不可以寫成 0。
        object["cpuPercent"] = tab.cpuPercent ?? NSNull()
        object["cpuMedian60s"] = tab.cpuMedian60s ?? NSNull()
        object["cpuSamples"] = tab.cpuSamples
        object["footprintBytes"] = tab.footprintBytes.map { Int($0) } ?? NSNull()
        object["network"] = tab.network.map(jsonUsage) ?? NSNull()
        return object
    }

    private func jsonUsage(_ usage: NetworkUsage) -> [String: Any] {
        var object: [String: Any] = [:]
        object["bytes"] = Int(usage.bytes)
        object["requests"] = usage.requestCount
        object["thirdPartyBytes"] = Int(usage.thirdPartyBytes)
        object["thirdPartyShare"] = usage.thirdPartyShare ?? NSNull()
        object["unknownByteRequests"] = usage.unknownByteRequests
        object["bytesByType"] = Self.jsonTypeTotals(usage.bytesByType)
        object["origins"] = usage.origins.map(jsonOrigin)
        object["otherOriginBytes"] = Int(usage.otherOriginBytes)
        object["overflowBytes"] = Int(usage.overflowBytes)
        object["hiddenOriginCount"] = usage.hiddenOriginCount
        object["consistent"] = usage.isConsistent
        return object
    }

    private func jsonOrigin(_ origin: OriginTotal) -> [String: Any] {
        var object: [String: Any] = [:]
        object["origin"] = origin.origin
        object["bytes"] = Int(origin.bytes)
        object["requests"] = origin.requestCount
        object["thirdParty"] = origin.isThirdParty
        return object
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

// MARK: - 隱私掃描

extension ReportDocument {

    /// 掃描**渲染結果**而不是欄位，令漏了消毒的新段落也抓得到。
    /// 網址不可以含 query、fragment 或 userinfo；全文不可以出現 `/Users/` 或家目錄。
    public func privacyIssues(homeDirectory: String? = nil) -> [String] {
        var texts: [(name: String, text: String)] = [
            ("markdown", markdown())
        ]
        if let data = try? json(), let string = String(data: data, encoding: .utf8) {
            texts.append(("json", string))
        }

        var issues: [String] = []
        for (name, text) in texts {
            for token in Self.urlTokens(in: text) {
                if token.contains("?") {
                    issues.append("\(name)：網址仍含 query → \(token)")
                }
                if token.contains("#") {
                    issues.append("\(name)：網址仍含 fragment → \(token)")
                }
                if let at = token.range(of: "://"), token[at.upperBound...].contains("@") {
                    issues.append("\(name)：網址含 userinfo → \(token)")
                }
            }
            if text.contains("/Users/") {
                issues.append("\(name)：含本機路徑 /Users/")
            }
            if let home = homeDirectory, home.count > 1, text.contains(home) {
                issues.append("\(name)：含家目錄 \(home)")
            }
        }
        return issues
    }

    /// 抽出所有像網址的片段。用來抓泄漏，寧願多抓，不要漏抓。
    static func urlTokens(in text: String) -> [String] {
        var results: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            for chunk in rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "|" }) {
                guard let range = chunk.range(of: "://") else { continue }
                // 往前找出 scheme。
                var start = range.lowerBound
                while start > chunk.startIndex {
                    let previous = chunk.index(before: start)
                    let character = chunk[previous]
                    if character.isLetter || character.isNumber || character == "+"
                        || character == "-" || character == "." {
                        start = previous
                    } else {
                        break
                    }
                }
                results.append(String(chunk[start...]))
            }
        }
        return results
    }
}
