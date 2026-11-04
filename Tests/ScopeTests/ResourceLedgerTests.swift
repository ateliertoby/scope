import Foundation
import Testing

@testable import Browser

/// C2 的純邏輯測試。
///
/// 這裡每一條都對應一個「寫錯也不會報錯，只會令數字看起來合理」的地方：
///
/// | 測試 | 沒有它會錯在哪 |
/// |---|---|
/// | CEF 型別映射 | 全部變成 `other`，「其他 82%」看起來很正常 |
/// | 消毒去 query | 報告裡出現 token／搜尋字 |
/// | 後綴比較 | `notexample.com` 被當成 `example.com` 的子網域 |
/// | IP 後綴 | `127.0.0.1` 與 `0.0.1` 被當成同站 |
/// | 未知 bytes | 「不知道」被當成 0，平均值全部偏低 |
/// | 來源上限 | 記憶體用量由遠端決定，而總量仍然「正確」 |
@Suite("C2 網路記帳")
struct ResourceLedgerTests {

    // MARK: - 夾具

    private func event(tab: UUID?,
                       url: String,
                       firstParty: String = "",
                       type: Int32 = 3,
                       bytes: Int64 = 100,
                       duration: Double = 1,
                       sequence: Int64 = 0,
                       truncated: Bool = false) -> ResourceEvent {
        ResourceEvent(sequence: sequence,
                      browserID: 1,
                      rawType: type,
                      url: url,
                      firstParty: firstParty,
                      transferBytes: bytes,
                      durationMS: duration,
                      httpStatus: 200,
                      urlTruncated: truncated,
                      tabID: tab)
    }

    // MARK: - 型別映射

    @Test("CEF 的資源類型原值映射到我們的分類")
    func cefTypeMapping() {
        // 數字取自 vendor/cef/include/internal/cef_types.h 的 cef_resource_type_t。
        let expected: [(Int32, ResourceType)] = [
            (0, .document),   // RT_MAIN_FRAME
            (1, .document),   // RT_SUB_FRAME（iframe 也是文件）
            (2, .css),        // RT_STYLESHEET
            (3, .script),     // RT_SCRIPT
            (4, .image),      // RT_IMAGE
            (5, .font),       // RT_FONT_RESOURCE
            (8, .media),      // RT_MEDIA
            (9, .script),     // RT_WORKER
            (12, .image),     // RT_FAVICON
            (13, .xhr),       // RT_XHR
            (15, .script),    // RT_SERVICE_WORKER
            (6, .other),      // RT_SUB_RESOURCE
            (99, .other)      // 未來新增的類型：落 other，不 crash
        ]
        for (raw, want) in expected {
            #expect(ResourceType(cefRawValue: raw) == want, "raw=\(raw)")
        }
    }

    @Test("全部映射都是 other 就代表映射壞了")
    func mappingDoesNotCollapseToOther() {
        let kinds = Set((0...15).map { ResourceType(cefRawValue: Int32($0)) })
        #expect(kinds.count >= 6)
    }

    // MARK: - 消毒

    @Test("消毒去掉 query 與 fragment，保留路徑")
    func sanitizeStripsQueryAndFragment() {
        #expect(URLSanitizer.sanitize("https://example.com/a/b?token=secret#frag")
                == "https://example.com/a/b")
        #expect(URLSanitizer.sanitize("https://example.com/?q=1") == "https://example.com/")
        #expect(URLSanitizer.sanitize("https://example.com/a") == "https://example.com/a")
    }

    @Test("file:// 只留檔名：報告不帶本機目錄結構")
    func sanitizeCollapsesLocalFilePaths() {
        // C4 實測撞到：報告的「最慢資源」出現了我們自己新分頁的完整路徑
        // （含用戶名與專案名）。D7 早就寫了這條規則，但一直沒有實作。
        #expect(URLSanitizer.sanitize("file:///Users/tester/Secret/contract.pdf")
                == "file://contract.pdf")
        #expect(URLSanitizer.sanitize("file://localhost/Users/tester/a/b.html")
                == "file://b.html")
        // 根目錄沒有檔名可留，但仍要是合法值（不是空字串）。
        #expect(URLSanitizer.sanitize("file:///") == "file:")
        // 來源分組：不同本機檔案不應該拆成幾十條來源。
        #expect(URLSanitizer.origin("file:///Users/tester/a/one.html") == "file:")
        #expect(URLSanitizer.origin("file:///Users/tester/b/two.html") == "file:")
        // 對照組：http(s) 的路徑要照留 —— 收掉路徑會令報告失去意義。
        #expect(URLSanitizer.sanitize("https://example.com/a/b?x=1")
                == "https://example.com/a/b")
    }

    @Test("origin 保留非預設埠、去掉帳號密碼")
    func originKeepsPortDropsUserInfo() {
        #expect(URLSanitizer.origin("https://user:pw@Example.COM:8443/a?b=1")
                == "https://example.com:8443")
        #expect(URLSanitizer.origin("https://example.com/a") == "https://example.com")
        // 沒有 host 的 scheme 不可以變成空字串，否則在排行裡消失。
        #expect(URLSanitizer.origin("data:text/html,hi") == "data:")
        #expect(URLSanitizer.origin("about:blank") == "about:")
    }

    @Test("主機解析：埠、IPv6 括號、尾點、大小寫")
    func hostParsing() {
        #expect(URLSanitizer.host("https://Example.COM.:443/a") == "example.com")
        #expect(URLSanitizer.host("http://127.0.0.1:8080/") == "127.0.0.1")
        #expect(URLSanitizer.host("http://[::1]:8080/x") == "::1")
        #expect(URLSanitizer.host("about:blank") == "")
    }

    // MARK: - 第三方判定

    @Test("後綴比較不可以把 notexample.com 當成子網域")
    func sameSiteRejectsLookalike() {
        #expect(!SiteRelation.isSameSite(firstParty: "https://example.com",
                                         request: "https://notexample.com/x"))
        #expect(!SiteRelation.isSameSite(firstParty: "https://example.com",
                                         request: "https://example.com.evil.net/x"))
    }

    @Test("子網域兩個方向都算同站")
    func sameSiteAcceptsSubdomains() {
        #expect(SiteRelation.isSameSite(firstParty: "https://example.com",
                                        request: "https://cdn.example.com/x"))
        #expect(SiteRelation.isSameSite(firstParty: "https://www.example.com",
                                        request: "https://example.com/x"))
    }

    @Test("IP 只認完全相同，後綴巧合不算")
    func sameSiteKeepsIPsApart() {
        #expect(SiteRelation.isSameSite(firstParty: "http://127.0.0.1:8000",
                                        request: "http://127.0.0.1:8001/x"))
        // 「127.0.0.1」字面上以「.0.0.1」結尾，純字串後綴會誤判成同站。
        #expect(!SiteRelation.isSameSite(firstParty: "http://127.0.0.1",
                                         request: "http://0.0.1/x"))
    }

    @Test("沒有第一方資訊時不指控第三方")
    func missingFirstPartyIsNotThirdParty() {
        #expect(SiteRelation.isSameSite(firstParty: "", request: "https://cdn.example.com/x"))
        #expect(!event(tab: nil, url: "https://cdn.example.com/x", firstParty: "").isThirdParty)
    }

    @Test("第三方資源標記與 bytes 分開累計")
    func thirdPartyAccounting() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: tab, url: "https://example.com/app.js", firstParty: "https://example.com", bytes: 1000),
            event(tab: tab, url: "https://cdn.other.net/lib.js", firstParty: "https://example.com", bytes: 4000)
        ])
        let report = ledger.report(titles: [tab: "example"])
        #expect(report.tabs.first?.bytes == 5000)
        #expect(report.tabs.first?.thirdPartyBytes == 4000)
        #expect(report.tabs.first?.thirdPartyShare == 0.8)
    }

    // MARK: - 「不知道」不等於 0

    @Test("bytes 未知的請求不會被算成 0 bytes")
    func unknownBytesStayUnknown() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: tab, url: "https://example.com/a.js", bytes: 500),
            event(tab: tab, url: "https://example.com/b.js", bytes: -1)
        ])
        let report = ledger.report(titles: [tab: "t"])
        #expect(report.unknownByteRequests == 1)
        #expect(report.tabs.first?.unknownByteRequests == 1)
        // 總量只計已知的，所以它是下限而不是總量 —— 報告要一併顯示未知的條數。
        #expect(report.totalBytes == 500)
        #expect(report.totalRequests == 2)
    }

    // MARK: - 聚合與排行

    @Test("按類型與來源聚合")
    func aggregatesByTypeAndOrigin() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: tab, url: "https://example.com/", type: 0, bytes: 1000),
            event(tab: tab, url: "https://example.com/a.css", type: 2, bytes: 200),
            event(tab: tab, url: "https://example.com/a.css?v=2", type: 2, bytes: 300),
            event(tab: tab, url: "https://cdn.example.com/a.png", type: 4, bytes: 5000)
        ])
        let report = ledger.report(titles: [tab: "t"])
        let row = try! #require(report.tabs.first)
        #expect(row.bytes == 6500)
        #expect(row.requestCount == 4)
        #expect(row.bytesByType[.document] == 1000)
        #expect(row.bytesByType[.css] == 500)
        #expect(row.bytesByType[.image] == 5000)
        // 兩條 a.css 帶不同 query，消毒之後應該聚到同一個來源的同一條路徑；
        // 來源層面只按 origin 聚，所以這裡是 2 個 origin。
        #expect(row.origins.count == 2)
        #expect(row.origins.first?.origin == "https://cdn.example.com")
    }

    @Test("來源排行由大到小，超出上限的進「其他」桶但總量仍然準確")
    func originRankingAndCap() {
        let tab = UUID()
        var ledger = NetworkLedger()
        var events: [ResourceEvent] = []
        for index in 0..<70 {
            events.append(event(tab: tab,
                                url: "https://host\(index).example.com/x",
                                bytes: Int64(index + 1)))
        }
        ledger.ingest(events)
        let row = try! #require(ledger.report(titles: [tab: "t"]).tabs.first)

        #expect(row.origins.count == NetworkLedger.originsInReport)
        #expect(row.origins.first?.bytes == 70)     // 最大那個，不是最先出現那個
        #expect(row.origins.last?.bytes == 66)
        // 上限 64：保留最大的 64 個（bytes 7…70），最小的 6 個進桶（1+2+3+4+5+6）。
        // 這一條是用來鎖住「保留最大的，不是最先來的」—— 第一版寫錯過。
        #expect(row.overflowBytes == 21)
        #expect(row.hiddenOriginCount == (64 - 5) + 1)
        // 總量必須仍然等於全部事件之和 —— 上限只影響「看得多細」，不改數字。
        #expect(row.bytes == UInt64((1...70).reduce(0, +)))
        // 而且報告要檢查得動自己的加總：列出 5 個 + 其餘有名 + 桶 = 總量。
        #expect(row.origins.reduce(UInt64(0)) { $0 + $1.bytes }
                + row.otherOriginBytes + row.overflowBytes == row.bytes)
    }

    @Test("未歸屬的事件分開列，而且不變式成立")
    func unattributedStaysSeparate() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: tab, url: "https://example.com/", bytes: 100),
            event(tab: nil, url: "https://prefetch.example.net/x", bytes: 900)
        ])
        let report = ledger.report(titles: [tab: "t"])
        #expect(report.attributedBytes == 100)
        #expect(report.unattributedBytes == 900)
        #expect(report.unattributedRequests == 1)
        #expect(report.totalBytes == 1000)
        #expect(report.isConsistent)
    }

    @Test("最慢 5 條按耗時排序")
    func slowestTopFive() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest((1...7).map { index in
            event(tab: tab, url: "https://example.com/r\(index)", duration: Double(index) * 10)
        })
        let report = ledger.report(titles: [tab: "t"])
        #expect(report.slowest.count == 5)
        #expect(report.slowest.first?.durationMS == 70)
        #expect(report.slowest.last?.durationMS == 30)
        #expect(report.slowest.first?.tabTitle == "t")
    }

    @Test("序號跳號會被抓出來")
    func sequenceGapsDetected() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([
            event(tab: tab, url: "https://example.com/a", sequence: 1),
            event(tab: tab, url: "https://example.com/b", sequence: 2),
            event(tab: tab, url: "https://example.com/c", sequence: 5)
        ])
        #expect(ledger.report(titles: [tab: "t"]).sequenceGaps == 2)
    }

    @Test("被截斷的網址會被數出來")
    func truncatedURLsCounted() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest([event(tab: tab, url: "https://example.com/long", truncated: true)])
        let report = ledger.report(titles: [tab: "t"])
        #expect(report.truncatedURLs == 1)
    }
}
