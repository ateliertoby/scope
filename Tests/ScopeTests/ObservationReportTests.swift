import Foundation
import Testing

@testable import Browser

/// C4 匯出報告的純邏輯。
///
/// 這裡每一條都對應一個「寫錯也照樣產生一份看起來合理的檔案」的地方：
///
/// | 錯法 | 症狀 | 測試 |
/// |---|---|---|
/// | `nil` 印成 0 | 讀的人以為那一頁沒在用資源（實際是不知道） | `unmeasuredIsDashNotZero` |
/// | 標題含 `\|` 不轉義 | 整張表從那一行開始錯位，而每一列仍然「有內容」 | `titleWithPipeDoesNotBreakTable` |
/// | 網址忘了消毒 | token／搜尋字進了要貼給人看的檔案 | `privacyScanCatchesLeaks` |
/// | 掃描器本身壞了 | 永遠回「乾淨」，於是上面那條永遠綠 | `privacyScanIsNotAlwaysClean` |
/// | 截短來源清單不清算 | 報告自檢等式失效，總量對不上 | `limitingOriginsKeepsBooksBalanced` |
/// | 已關閉分頁被當成開著 | 報告與面板的次序、數量不一致 | `closedTabIsMarkedNotHidden` |
@Suite("C4 匯出報告")
struct ObservationReportTests {

    // MARK: - 夾具

    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func identity(_ index: Int, title: String) -> TabIdentity {
        TabIdentity(id: UUID(), browserID: index + 1, title: title)
    }

    private func process(_ pid: Int32, cpu: Double?, bytes: UInt64) -> ProcessResource {
        ProcessResource(pid: pid, role: "renderer", cpuPercent: cpu, footprintBytes: bytes)
    }

    private func event(tab: UUID?,
                       url: String,
                       type: Int32 = 3,
                       bytes: Int64 = 100,
                       duration: Double = 10,
                       ttfb: Double? = nil,
                       sequence: Int64 = 0) -> ResourceEvent {
        ResourceEvent(sequence: sequence,
                      browserID: 1,
                      rawType: type,
                      url: url,
                      firstParty: "https://example.com/",
                      transferBytes: bytes,
                      durationMS: duration,
                      ttfbMS: ttfb,
                      httpStatus: 200,
                      urlTruncated: false,
                      tabID: tab)
    }

    private func metadata(samples: Int = 42, seconds: Double = 42) -> ReportDocument.Metadata {
        ReportDocument.Metadata(generatedAt: fixedDate,
                                engine: "156.0.14+test",
                                samplingSeconds: seconds,
                                samples: samples)
    }

    /// 一個「正常」的兩分頁世界：一個量到、一個量不到。
    private func sampleDocument(extraEvents: [ResourceEvent] = [],
                                slowest: [ResourceEvent] = []) -> (ReportDocument, TabIdentity, TabIdentity) {
        let measured = identity(0, title: "Example Domain")
        let pending = identity(1, title: "Pending Tab")
        let resources = ResourceAttribution.build(tabs: [measured, pending],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 1.5, bytes: 36_000_000)])

        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: measured.id, url: "https://example.com/", type: 0, bytes: 1_000, sequence: 1),
            event(tab: measured.id, url: "https://cdn.example.net/a.js", type: 3, bytes: 4_000, sequence: 2),
            event(tab: measured.id, url: "https://tracker.other.test/p.gif", type: 4, bytes: 500, sequence: 3)
        ] + extraEvents + slowest)

        let document = ReportDocument.build(resources: resources,
                                            network: ledger.report(titles: [measured.id: measured.title,
                                                                            pending.id: pending.title]),
                                            metadata: metadata())
        return (document, measured, pending)
    }

    // MARK: - 量不到 ≠ 0

    @Test("量不到：Markdown 是「—」，JSON 是 null（不是 0）")
    func unmeasuredIsDashNotZero() throws {
        let (document, _, pending) = sampleDocument()
        let row = try #require(document.tabs.first { $0.id == pending.id })

        #expect(row.cpuPercent == nil)
        #expect(row.cpuText() == "—")
        #expect(row.footprintText() == "—")
        // 這一行沒有任何網路事件 —— 但「未量到」與「0 bytes」在報告裡
        // 必須分得開，否則讀的人會以為這一頁沒有下載任何東西。
        #expect(row.bytesText() == "—")
        #expect(row.thirdPartyText() == "—")

        let json = try JSONSerialization.jsonObject(with: document.json()) as? [String: Any]
        let tabs = try #require(json?["tabs"] as? [[String: Any]])
        let jsonRow = try #require(tabs.first { ($0["title"] as? String) == "Pending Tab" })
        #expect(jsonRow["cpuPercent"] is NSNull)
        #expect(jsonRow["footprintBytes"] is NSNull)
        #expect(jsonRow["network"] is NSNull)
        #expect(jsonRow["state"] as? String == MeasurementState.pending.rawValue)
    }

    @Test("量到 0：顯示 0，不是「—」")
    func measuredZeroIsZero() throws {
        let tab = identity(0, title: "Idle")
        let resources = ResourceAttribution.build(tabs: [tab],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 0, bytes: 0)])
        var ledger = NetworkLedger()
        ledger.ingest([event(tab: tab.id, url: "https://example.com/", type: 0, bytes: 0)])
        let document = ReportDocument.build(resources: resources,
                                            network: ledger.report(titles: [tab.id: tab.title]),
                                            metadata: metadata())
        let row = try #require(document.tabs.first)
        #expect(row.cpuText() == "0.0%")
        #expect(row.footprintText() == "0 B")
        #expect(row.bytesText() == "0 B")
    }

    // MARK: - 表格轉義

    @Test("標題含 | 不會令表格錯位")
    func titleWithPipeDoesNotBreakTable() throws {
        let evil = identity(0, title: "A | B | C")
        let resources = ResourceAttribution.build(tabs: [evil],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 1, bytes: 1_000)])
        let document = ReportDocument.build(resources: resources,
                                            network: NetworkLedger().report(titles: [:]),
                                            metadata: metadata())
        let markdown = document.markdown()
        #expect(markdown.contains("A \\| B \\| C"))

        // 真正的判準：表格那一行的 `|` 分隔數要與表頭一致。
        let header = try #require(markdown.split(separator: "\n").first { $0.hasPrefix("| # |") })
        let row = try #require(markdown.split(separator: "\n").first { $0.contains("A \\| B") })
        #expect(Self.columnCount(String(row)) == Self.columnCount(String(header)))
    }

    /// 計算一行有幾個表格分隔符（`\|` 不算）。
    private static func columnCount(_ line: String) -> Int {
        var count = 0
        var escaped = false
        for character in line {
            if escaped {
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if character == "|" {
                count += 1
            }
        }
        return count
    }

    // MARK: - 隱私

    @Test("乾淨的報告：掃描零問題")
    func cleanReportHasNoPrivacyIssues() {
        let (document, _, _) = sampleDocument()
        #expect(document.privacyIssues().isEmpty)
    }

    @Test("掃描器抓得到泄漏（不是永遠回乾淨）")
    func privacyScanCatchesLeaks() {
        // **為什麼用「標題」而不是「網址」做對照組**：
        // `ResourceEvent` 在進入聚合層那一刻已經消毒（D7），所以網路路徑
        // 根本產生不出一條帶 query 的網址 —— 那正是設計要的效果。
        //
        // 真正還會帶著原始字串進報告的欄位是**分頁標題**：它是網頁給的
        // 任意文字。於是掃描器的價值就在這裡：它驗的不是「我有沒有記得
        // 消毒網址」，而是「有沒有一個我忘了的欄位把原始內容帶出來」。
        let leakyTitle = "Search: https://example.com/?q=secret&token=abc"
        let leaky = identity(0, title: leakyTitle)
        let resources = ResourceAttribution.build(tabs: [leaky],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 1, bytes: 1_000)])
        let document = ReportDocument.build(resources: resources,
                                            network: NetworkLedger().report(titles: [:]),
                                            metadata: metadata())
        let issues = document.privacyIssues()
        #expect(!issues.isEmpty, "掃描器對明顯的泄漏回「乾淨」—— 它是壞的")
        #expect(issues.contains { $0.contains("query") })

        // 對照組二：本機路徑（同樣藏在標題裡）。
        let homed = identity(0, title: "file:///Users/tester/Documents/secret.html")
        let resources2 = ResourceAttribution.build(tabs: [homed],
                                                   mapping: [1: [100]],
                                                   processes: [process(100, cpu: 1, bytes: 1_000)])
        let homeDocument = ReportDocument.build(resources: resources2,
                                                network: NetworkLedger().report(titles: [:]),
                                                metadata: metadata())
        #expect(homeDocument.privacyIssues().contains { $0.contains("/Users/") })
    }

    @Test("網路路徑的網址在進入報告前已經消毒（D7 的實際效果）")
    func networkURLsAreAlreadySanitized() throws {
        var ledger = NetworkLedger()
        let tab = identity(0, title: "Search")
        ledger.ingest([event(tab: tab.id,
                             url: "https://example.com/search?q=secret&token=abc",
                             type: 0, bytes: 10, duration: 900, ttfb: 100)])
        let report = ledger.report(titles: [tab.id: tab.title])
        let slow = try #require(report.slowest.first)
        #expect(slow.url == "https://example.com/search")
        #expect(!slow.url.contains("?"))
    }

    // MARK: - 自檢等式

    @Test("截短來源清單之後，加總等式仍然成立")
    func limitingOriginsKeepsBooksBalanced() {
        var ledger = NetworkLedger()
        let tab = identity(0, title: "Many origins")
        var events: [ResourceEvent] = []
        for index in 0..<10 {
            events.append(event(tab: tab.id,
                                url: "https://origin\(index).test/x",
                                type: 4,
                                bytes: Int64((index + 1) * 100),
                                sequence: Int64(index)))
        }
        ledger.ingest(events)

        let full = ledger.report(titles: [tab.id: tab.title], originsPerTab: 12)
        let limited = full.limited(toOrigins: 3)
        let row = limited.tabs[0]

        #expect(row.origins.count == 3)
        // 最重要的三條：總量不變、等式成立、「其他」桶接到被截掉的部分。
        #expect(row.bytes == full.tabs[0].bytes)
        #expect(row.origins.reduce(UInt64(0)) { $0 + $1.bytes }
                + row.otherOriginBytes + row.overflowBytes == row.bytes)
        #expect(row.otherOriginBytes > full.tabs[0].otherOriginBytes)
        #expect(row.hiddenOriginCount == full.tabs[0].hiddenOriginCount)
    }

    // MARK: - 已關閉的分頁

    @Test("已關閉的分頁：仍然列出、標記，但不當成開著")
    func closedTabIsMarkedNotHidden() throws {
        let open = identity(0, title: "Open Tab")
        let resources = ResourceAttribution.build(tabs: [open],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 1, bytes: 1_000)])
        let closedID = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: open.id, url: "https://example.com/", type: 0, bytes: 100, sequence: 1),
            // 關掉之後才結算完的流量。不列出來，報告的總量就會對不上。
            event(tab: closedID, url: "https://closed.test/x", type: 0, bytes: 900, sequence: 2)
        ])
        let document = ReportDocument.build(
            resources: resources,
            network: ledger.report(titles: [open.id: "Open Tab", closedID: "Closed Tab"]),
            metadata: metadata())

        #expect(document.tabs.count == 2)
        let closed = try #require(document.tabs.first { $0.id == closedID })
        #expect(closed.isOpen == false)
        #expect(closed.cpuPercent == nil)
        #expect(closed.network?.bytes == 900)
        #expect(document.markdown().contains("（已關閉）"))
        // 總量必須包含它，否則「加總 = 總量」會靜靜失效。
        #expect(document.network.totalBytes == 1_000)
    }

    // MARK: - JSON 契約

    @Test("JSON：schema、排序、bytesByType 鍵、慢資源的 nil")
    func jsonContract() throws {
        let (_, measured, _) = sampleDocument()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: measured.id, url: "https://example.com/", type: 0, bytes: 1_000, duration: 5, sequence: 1),
            event(tab: measured.id, url: "https://cdn.example.net/a.js", type: 3, bytes: 4_000, duration: 8, sequence: 2),
            event(tab: measured.id, url: "https://tracker.other.test/p.gif", type: 4, bytes: 500, duration: 9, sequence: 3),
            event(tab: measured.id, url: "https://slow.test/x", type: 0, bytes: 2_000,
                  duration: 3_000, ttfb: 120, sequence: 4)
        ])
        let document2 = ReportDocument.build(
            resources: ResourceAttribution.build(tabs: [measured],
                                                 mapping: [1: [100]],
                                                 processes: [process(100, cpu: 1.5, bytes: 36_000_000)]),
            network: ledger.report(titles: [measured.id: measured.title]),
            metadata: metadata())
        let document = document2
        let data = try document.json()
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["schema"] as? String == "scope.observability/1")
        #expect(object["generatedAt"] as? String == "2027-01-15T08:00:00Z")

        let tabs = try #require(object["tabs"] as? [[String: Any]])
        #expect(tabs.count == 1)
        let measuredRow = try #require(tabs.first { ($0["title"] as? String) == measured.title })
        #expect(measuredRow["cpuPercent"] as? Double == 1.5)
        let network = try #require(measuredRow["network"] as? [String: Any])
        let types = try #require(network["bytesByType"] as? [String: Any])
        #expect(types["script"] as? Int == 4_000)
        #expect(types["document"] as? Int == 3_000)   // 主文件 1000 + slow.test/x 2000
        #expect(network["consistent"] as? Bool == true)

        let slowest = try #require(object["slowest"] as? [[String: Any]])
        let slow = try #require(slowest.first { ($0["url"] as? String) == "https://slow.test/x" })
        #expect(slow["ttfbMS"] as? Double == 120)
        #expect(slow["durationMS"] as? Double == 3_000)

        // 鍵的次序固定才可以 diff。
        let text = try #require(String(data: data, encoding: .utf8))
        let schemaIndex = try #require(text.range(of: "\"schema\""))
        let tabsIndex = try #require(text.range(of: "\"tabs\""))
        #expect(schemaIndex.lowerBound < tabsIndex.lowerBound)
    }

    @Test("未知 bytes 的請求：JSON 是 null，不是 -1")
    func unknownBytesIsNullInJSON() throws {
        let tab = identity(0, title: "Unknown")
        let resources = ResourceAttribution.build(tabs: [tab],
                                                  mapping: [1: [100]],
                                                  processes: [process(100, cpu: 1, bytes: 1_000)])
        var ledger = NetworkLedger()
        ledger.ingest([event(tab: UUID(), url: "https://slow.test/y", type: 0,
                             bytes: -1, duration: 500, sequence: 1)])
        let document = ReportDocument.build(resources: resources,
                                            network: ledger.report(titles: [tab.id: tab.title]),
                                            metadata: metadata())
        let object = try #require(try JSONSerialization.jsonObject(with: document.json()) as? [String: Any])
        let slowest = try #require(object["slowest"] as? [[String: Any]])
        #expect(slowest[0]["bytes"] is NSNull)
        #expect(document.markdown().contains("—"))
    }

    @Test("Markdown 有齊必要段落，不會是一份「看起來像報告」的空殼")
    func markdownHasRequiredSections() {
        let (document, _, _) = sampleDocument()
        let markdown = document.markdown()
        for section in ["# Scope 用量報告", "## 分頁", "## 未歸因",
                        "## 每個分頁的來源", "## 記帳健康度"] {
            #expect(markdown.contains(section), "缺少段落：\(section)")
        }
        // 沒有量到網路事件時，「按類型」與「最慢資源」不應該印一張空表。
        #expect(!markdown.contains("## 最慢的 0 條資源"))
    }
}
