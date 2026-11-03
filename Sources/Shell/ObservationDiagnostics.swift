import AppKit
import Browser
import CEFContent
import Darwin

/// M2 的量測台：C0（握手）與 C1（取樣、歸因、三態）都在這裡。
///
/// 每一條斷言都對應一個「看起來合理但其實錯」的答案：
///
/// | 斷言 | 如果沒有它，會錯在哪 |
/// |---|---|
/// | 回報的 pid 全部是真實 renderer | 量的可能是別的進程，而所有數字都合理 |
/// | 歸因總和 = renderer 總和 | 漏算或重複算，排行失真但看不出來 |
/// | 每個 tab 都有 RSS | `pending` 被當成 0 MB 顯示 |
/// | 殺掉 renderer 之後不是「若無其事」 | 死掉的 tab 繼續顯示舊數字 |
/// | 關掉 tab 之後映射消失 | 地圖隨開關長大，pid 重用時接到錯的 tab |
@MainActor
enum ObservationDiagnostics {

    // MARK: - 設定

    /// 用 soak 那份站清單的前 4 個，再加一個重複的 site。
    ///
    /// 重複的那個是唯一能驗「兩個 tab 共用一個 renderer」的場景，
    /// 而這個場景正是 D2 攤分規則存在的理由。
    private static var sites: [String] {
        // `SCOPE_OBS_SITES="url1,url2"` 可以換掉預設清單。用途：把「5 個站同時載入」
        // 拆成「一個站單獨載入」來對照 —— 兩者的耗時差很遠，而原因可能是排隊
        // 而不是伺服器（C2 就是靠這個拆開一個 10 秒的 document）。
        if let override = ProcessInfo.processInfo.environment["SCOPE_OBS_SITES"] {
            let list = override.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !list.isEmpty {
                return list
            }
        }
        let base = Array(SoakDiagnostics.sites.prefix(4))
        return base + [base[0]]
    }

    private static let logPath = "/tmp/scope-handshake.log"
    private static let sentinelPath = "/tmp/scope-handshake-on"

    // MARK: - 狀態

    private static var controller: BrowserWindowController?
    private static var stepIndex = 0
    private static var failures: [String] = []
    private static var everMapped: Set<Int> = []
    private static var killedPID: Int32?
    private static var killedTabID: UUID?
    private static var terminationsBeforeKill = 0
    private static var closedBrowserID: Int?

    /// C2：累積的網路記帳。排空是消費性的，所以整個診斷只養一個。
    private static var ledger = NetworkLedger()
    /// 軟重載／硬重載那一段的量。兩個要對照。
    private static var softReloadUsage = (bytes: UInt64(0), requests: 0)
    private static var hardReloadUsage = (bytes: UInt64(0), requests: 0)
    private static var reloadTabID: UUID?

    // MARK: - 入口

    /// `SCOPE_OBS_TEST=1`
    static func scheduleIfRequested() {
        guard ProcessInfo.processInfo.environment["SCOPE_OBS_TEST"] != nil else {
            return
        }
        prepareLog()
        ObservationSampler.shared.start()
        waitForWindow(attempt: 0)
    }

    private static func prepareLog() {
        try? FileManager.default.removeItem(atPath: logPath)
        FileManager.default.createFile(atPath: sentinelPath, contents: Data())
        Observation.resetHandshake()
        ResourceStream.reset()
    }

    private static func waitForWindow(attempt: Int) {
        guard attempt < 120 else {
            print("[obs] 等不到視窗，放棄")
            finish()
            return
        }
        after(0.2) {
            guard let found = NSApp.windows
                .compactMap({ $0.windowController as? BrowserWindowController })
                .first,
                let window = found.window,
                window.isVisible,
                let surface = found.debugActiveCEFSurface,
                surface.isBrowserCreated
            else {
                waitForWindow(attempt: attempt + 1)
                return
            }
            controller = found
            start()
        }
    }

    // MARK: - 流程

    private static func start() {
        print("")
        print("== M2 C0／C1／C2：握手、取樣、歸因、網路記帳 ==")
        for (index, site) in sites.enumerated() {
            print("        \(index): \(site)")
        }
        advance()
    }

    private static func openTabs() {
        controller!.debugLoad(URL(string: sites[0])!)
        for raw in sites.dropFirst() {
            guard let url = URL(string: raw) else { continue }
            controller!.openNewTab(url: url)
        }
        print("[obs] 已開 \(controller!.tabCount) 個分頁，等 15 秒讓握手與載入完成…")
        after(15.0) { advance() }
    }

    /// 第一次完整取樣：C0 的握手斷言 + C1 的歸因斷言。
    private static func firstSample() {
        let report = buildReport()
        printHandshakeSummary()
        printResourceTable(report, label: "第一次取樣")
        printHelperRoles()
        printKindCounts()
        print("")
        checkHandshake(report)
        checkAttribution(report)
        checkSamplingCost()
        advance()
    }

    /// 殺掉一個 renderer，驗「死了」與「量不到」在畫面上分得開。
    private static func killRenderer() {
        let tabs = controller!.debugTabs
        guard tabs.count > 1 else {
            print("[obs] 分頁不足，跳過殺 renderer 的測試")
            advance()
            return
        }
        let target = tabs[1]
        let mapping = Observation.rendererPIDsByBrowser
        guard let pid = mapping[target.browserIdentifier]?.first else {
            print("[obs] tab #1 沒有 pid，跳過殺 renderer 的測試")
            advance()
            return
        }
        killedPID = pid
        killedTabID = target.id
        terminationsBeforeKill = CEFEngine.rendererTerminations
        print("")
        print("[obs] 殺掉 tab #1（\(target.title)）的 renderer pid=\(pid)…")
        kill(pid, SIGKILL)
        after(5.0) { advance() }
    }

    private static func verifyAfterKill() {
        let report = buildReport()
        printResourceTable(report, label: "殺掉 renderer 之後")

        guard let killedTabID, let killedPID else {
            advance()
            return
        }
        let row = report.tabs.first { $0.id == killedTabID }
        let browserID = controller!.debugTabs.first { $0.id == killedTabID }?.browserIdentifier ?? -1
        let stillUsingDeadPID = Observation.rendererPIDsByBrowser[browserID]?.contains(killedPID) ?? false

        print("        tab 狀態 = \(row?.state.rawValue ?? "（找不到）")"
              + "，舊 pid 仍在映射 = \(stillUsingDeadPID ? "是" : "否")"
              + "，renderer 終止計數 \(terminationsBeforeKill) → \(CEFEngine.rendererTerminations)")

        // 兩種正確結果：stale（死了，未恢復），或者已經換了新 pid 繼續跑。
        // 錯的是第三種：若無其事地繼續用死掉的 pid 顯示數字。
        let notPretending = (row?.state == .stale) || !stillUsingDeadPID
        check("殺掉 renderer 之後沒有若無其事", notPretending,
              detail: "state=\(row?.state.rawValue ?? "?")")

        check("renderer 死亡有被計數（不是靜靜重載）",
              CEFEngine.rendererTerminations > terminationsBeforeKill,
              detail: "\(terminationsBeforeKill) → \(CEFEngine.rendererTerminations)")

        advance()
    }

    /// 關掉一個分頁，驗映射表會忘記它。
    private static func closeTabAndVerify() {
        let tabs = controller!.debugTabs
        guard let last = tabs.last else {
            advance()
            return
        }
        closedBrowserID = last.browserIdentifier
        print("")
        print("[obs] 關掉最後一個分頁（bid=\(last.browserIdentifier)）…")
        controller!.debugCloseTab(index: last.index)
        after(3.0) {
            let mapping = Observation.rendererPIDsByBrowser
            let stillThere = closedBrowserID.map { mapping[$0] != nil } ?? false
            print("        關閉後映射表條目數 = \(mapping.count)"
                  + "，舊 bid 仍在 = \(stillThere ? "是" : "否")")
            check("關掉分頁之後映射表忘記它", !stillThere,
                  detail: "bid=\(closedBrowserID.map(String.init) ?? "?")")
            advance()
        }
    }

    // MARK: - C2：網路記帳

    /// 上一份網路報告。`tabUsage` 用它，避免重複排空（排空是消費性的）。
    ///
    /// 用 optional 而不是「造一份空報告」：`NetworkReport` 的成員初始化器是
    /// internal，而且一份「看起來像真的」的空報告比 nil 更危險 —— 它會令
    /// 「還沒有資料」與「量到 0」再次混在一起。
    private static var lastNetworkReport: NetworkReport?

    /// 把引擎的環排空 → 轉成 `ResourceEvent` → 餵給 ledger → 回一份報告。
    ///
    /// 轉換刻意逐個欄位寫出來，不用一行 `map`：漏一個欄位（例如 `urlTruncated`）
    /// 不會編譯失敗，只會令報告安靜地少一種資訊。
    @discardableResult
    private static func drainNetwork() -> NetworkReport {
        let samples = ResourceStream.drain()
        let tabs = controller.map { $0.debugTabs } ?? []
        var tabIDByBrowser: [Int: UUID] = [:]
        var titles: [UUID: String] = [:]
        for tab in tabs {
            tabIDByBrowser[tab.browserIdentifier] = tab.id
            titles[tab.id] = tab.title
        }
        let events = samples.map { sample in
            ResourceEvent(sequence: sample.sequence,
                          browserID: sample.browserID,
                          rawType: sample.rawType,
                          url: sample.url,
                          firstParty: sample.firstParty,
                          transferBytes: sample.transferBytes,
                          durationMS: sample.durationMS,
                          ttfbMS: sample.ttfbMS,
                          httpStatus: sample.httpStatus,
                          urlTruncated: sample.urlTruncated,
                          tabID: tabIDByBrowser[sample.browserID])
        }
        ledger.noteEngineCounters(dropped: ResourceStream.droppedEvents,
                                  cancelled: ResourceStream.cancelledRequests)
        ledger.ingest(events)
        let report = ledger.report(titles: titles)
        lastNetworkReport = report
        return report
    }

    /// 每個分頁目前的 bytes／條數，用來算「這一段去了哪裡」。
    private static func rowSnapshot() -> [UUID: (bytes: UInt64, requests: Int)] {
        var result: [UUID: (bytes: UInt64, requests: Int)] = [:]
        for row in lastNetworkReport?.tabs ?? [] {
            result[row.id] = (row.bytes, row.requestCount)
        }
        return result
    }

    /// 印出「相對上一份報告，哪些分頁變了」。
    ///
    /// 為什麼需要：重載之後如果某個分頁顯示 0 條，有兩種完全不同的原因 ——
    /// 「真的沒有請求」與「有請求但歸到別處」。只看單一分頁的數字分不出來。
    private static func printDeltas(since before: [UUID: (bytes: UInt64, requests: Int)]) {
        for row in lastNetworkReport?.tabs ?? [] {
            let old = before[row.id] ?? (0, 0)
            if row.bytes != old.bytes || row.requestCount != old.requests {
                let bytes = row.bytes >= old.bytes ? row.bytes - old.bytes : 0
                let requests = max(0, row.requestCount - old.requests)
                print("        → [\(row.id.uuidString.prefix(8))] \(row.title.prefix(18)) +"
                      + "\(formatByteCount(bytes))／+\(requests) 條")
            }
        }
    }

    private static func tabUsage(_ id: UUID) -> (bytes: UInt64, requests: Int) {
        guard let row = lastNetworkReport?.tabs.first(where: { $0.id == id }) else {
            return (0, 0)
        }
        return (row.bytes, row.requestCount)
    }

    private static func networkAccounting() {
        let report = drainNetwork()
        print("")
        print("[obs] 網路：排空 \(ResourceStream.completedRequests) 條完成、"
              + "\(ResourceStream.cancelledRequests) 條取消；環容量 \(ResourceStream.drainCapacity)")
        printNetworkTable(report)
        checkNetwork(report)
        advance()
    }

    /// 軟重載：量一份「有快取」的 baseline，之後與硬重載對照。
    ///
    /// 這個對照是 C2 的關鍵：如果兩種重載收到的 bytes 一樣，代表我們的記帳
    /// 根本沒有跟著真實網路流量走（可能每個請求都報同一個數字，或者全部 0）。
    private static func softReload() {
        guard let found = controller,
              let tab = found.debugTabs.first,
              let surface = found.debugSurface(at: 0) else {
            print("[obs] 找不到可分頁，跳過重載對照")
            advance()
            return
        }
        reloadTabID = tab.id
        found.debugActivate(index: 0)
        drainNetwork()
        let before = tabUsage(tab.id)
        // 引擎側的計數器：用它分辨「完全沒有請求」與「有請求但歸到別處」。
        // 只有分頁 bytes 的話，兩者都會顯示 0，而 0 看起來一樣。
        let startedBefore = ResourceStream.startedRequests
        let completedBefore = ResourceStream.completedRequests
        let rowsBefore = rowSnapshot()
        print("")
        print("[obs] 軟重載 tab #0（\(tab.title)）id=\(tab.id.uuidString.prefix(8))"
              + "，surface bid=\(surface.browserIdentifier)")
        surface.reload()
        after(6.0) {
            drainNetwork()
            let now = tabUsage(tab.id)
            softReloadUsage = (now.bytes >= before.bytes ? now.bytes - before.bytes : 0,
                               max(0, now.requests - before.requests))
            print("        軟重載收到 \(formatByteCount(softReloadUsage.bytes))／\(softReloadUsage.requests) 條"
                  + "（引擎：開始 \(ResourceStream.startedRequests - startedBefore)"
                  + "、完成 \(ResourceStream.completedRequests - completedBefore)）")
            printDeltas(since: rowsBefore)
            advance()
        }
    }

    /// 硬重載（繞過快取）：bytes 一定要上升。
    private static func hardReload() {
        guard let found = controller,
              let tabID = reloadTabID,
              let tab = found.debugTabs.first(where: { $0.id == tabID }),
              let surface = found.debugSurface(at: tab.index) else {
            print("[obs] 找不到可分頁，跳過硬重載")
            advance()
            return
        }
        let before = tabUsage(tabID)
        let startedBefore = ResourceStream.startedRequests
        let completedBefore = ResourceStream.completedRequests
        let rowsBefore = rowSnapshot()
        print("")
        print("[obs] 硬重載（繞過快取）tab #0（\(tab.title)）id=\(tab.id.uuidString.prefix(8))"
              + "，surface bid=\(surface.browserIdentifier)")
        surface.reloadIgnoringCache()
        after(6.0) {
            let report = drainNetwork()
            let now = tabUsage(tabID)
            hardReloadUsage = (now.bytes >= before.bytes ? now.bytes - before.bytes : 0,
                               max(0, now.requests - before.requests))
            print("        硬重載收到 \(formatByteCount(hardReloadUsage.bytes))／\(hardReloadUsage.requests) 條"
                  + "（引擎：開始 \(ResourceStream.startedRequests - startedBefore)"
                  + "、完成 \(ResourceStream.completedRequests - completedBefore)"
                  + "；軟重載 \(formatByteCount(softReloadUsage.bytes))／\(softReloadUsage.requests) 條）")
            printDeltas(since: rowsBefore)

            check("硬重載真的重新下載（bytes > 0）", hardReloadUsage.bytes > 0,
                  detail: formatByteCount(hardReloadUsage.bytes))
            check("硬重載收到的 bytes 不少於軟重載", hardReloadUsage.bytes >= softReloadUsage.bytes,
                  detail: "\(formatByteCount(softReloadUsage.bytes)) → \(formatByteCount(hardReloadUsage.bytes))")
            // 對照組：如果軟重載完全命中快取（0 bytes）而硬重載不是 0，
            // 那就直接證明記帳跟著真實流量走。
            if softReloadUsage.bytes == 0 {
                print("        對照成立：軟重載 0 bytes（全快取），硬重載 "
                      + formatByteCount(hardReloadUsage.bytes))
            }
            print("        累計總量 \(formatByteCount(report.totalBytes))／\(report.totalRequests) 條")
            advance()
        }
    }

    private static func printNetworkTable(_ report: NetworkReport) {
        print("")
        print("[obs] 用量（事件 \(report.totalRequests) 條；丟棄 \(report.droppedEvents)"
              + "；跳號 \(report.sequenceGaps)；截斷 \(report.truncatedURLs)"
              + "；未知 bytes \(report.unknownByteRequests) 條）")
        print("        #  bytes      條數  第三方  未知  分頁")
        for (rank, row) in report.rankedByBytes().enumerated() {
            let share = row.thirdPartyShare.map { String(format: "%3.0f%%", $0 * 100) } ?? "  —"
            print("        \(rank + 1)  " + formatByteCount(row.bytes)
                    .padding(toLength: 9, withPad: " ", startingAt: 0)
                  + " \(String(format: "%4d", row.requestCount))   \(share)"
                  + "   \(String(format: "%3d", row.unknownByteRequests))   \(row.title.prefix(30))")
        }
        let types = ResourceType.allCases.compactMap { type -> String? in
            guard let bytes = report.bytesByType[type], bytes > 0 else { return nil }
            return "\(type.rawValue) \(formatByteCount(bytes))"
        }
        print("        類型：" + (types.isEmpty ? "（無）" : types.joined(separator: "／")))
        print("        合計 \(formatByteCount(report.totalBytes))／\(report.totalRequests) 條"
              + "（已歸因 \(formatByteCount(report.attributedBytes))"
              + " + 未歸屬 \(formatByteCount(report.unattributedBytes))）"
              + "  一致=\(report.isConsistent ? "是" : "否")")

        // 每個分頁只列前 3 個來源：全部列出來會令輸出長得沒有人想看。
        print("")
        print("[obs] 每個分頁的來源前三")
        for row in report.rankedByBytes() {
            print("        \(row.title.prefix(28))")
            for origin in row.origins.prefix(3) {
                print("          \(origin.isThirdParty ? "第三方" : "第一方")  "
                      + formatByteCount(origin.bytes).padding(toLength: 9, withPad: " ", startingAt: 0)
                      + " \(String(format: "%3d", origin.requestCount)) 條  \(origin.origin)")
            }
            if row.hiddenOriginCount > 0 {
                print("          其他 \(row.hiddenOriginCount) 個來源："
                      + formatByteCount(row.otherOriginBytes + row.overflowBytes))
            }
        }

        print("")
        print("[obs] 最慢的 \(report.slowest.count) 條資源")
        for slow in report.slowest {
            let bytes = slow.bytes.map { formatByteCount(UInt64(max($0, 0))) } ?? "—"
            let ttfb = slow.ttfbMS.map { String(format: "TTFB %.0fms", $0) } ?? "TTFB —"
            print("        \(String(format: "%7.1f", slow.durationMS))ms  "
                  + slow.type.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)
                  + " \(slow.httpStatus)  \(ttfb.padding(toLength: 13, withPad: " ", startingAt: 0))"
                  + bytes.padding(toLength: 9, withPad: " ", startingAt: 0)
                  + " \(slow.url.prefix(64))")
        }
    }

    private static func checkNetwork(_ report: NetworkReport) {
        check("有記到網路請求", report.totalRequests > 0, detail: "\(report.totalRequests) 條")

        // **空資料是所有斷言的沉默殺手。**
        //
        // 第一版沒有這條：把請求記帳整個關掉之後，只有 4 條紅，另外 6 條照樣綠 ——
        // 「每個分頁的來源加總 = 該分頁 bytes（0 個分頁全部對得上）」、
        // 「網址全部消毒過（0 條全部乾淨）」這些在零資料時全部成立。
        // 有這條之後，「有沒有量到」與「量得對不對」就是兩件分開的事。
        let expectedTabs = controller?.debugTabs.count ?? 0
        check("報告涵蓋所有分頁", expectedTabs > 0 && report.tabs.count == expectedTabs,
              detail: "\(report.tabs.count)/\(expectedTabs)")
        check("沒有因為環滿而丟棄事件", report.droppedEvents == 0,
              detail: "丟棄 \(report.droppedEvents)／容量 \(ResourceStream.drainCapacity)")
        check("事件序號沒有跳號", report.sequenceGaps == 0, detail: "跳號 \(report.sequenceGaps)")

        // C1 那條不變式的網路版：每個分頁的來源加總必須等於它的 bytes。
        // 少了 `otherOriginBytes`／`overflowBytes` 這兩塊，「只顯示前 5 名」與
        // 「有來源沒被算」在畫面上長得一模一樣。
        let badTabs = report.tabs.filter { row in
            row.origins.reduce(UInt64(0)) { $0 + $1.bytes }
                + row.otherOriginBytes + row.overflowBytes != row.bytes
        }
        check("每個分頁的來源加總 = 該分頁 bytes",
              badTabs.isEmpty && report.tabs.count == expectedTabs,
              detail: badTabs.isEmpty ? "\(report.tabs.count) 個分頁全部對得上"
                                      : badTabs.map(\.title).joined(separator: ", "))

        check("歸因總和 = 網路總量", report.isConsistent && report.totalBytes > 0,
              detail: "\(formatByteCount(report.attributedBytes)) + "
                    + "\(formatByteCount(report.unattributedBytes)) = \(formatByteCount(report.totalBytes))")

        let silent = report.tabs.filter { $0.requestCount == 0 }
        check("每個分頁都有網路用量", silent.isEmpty && report.tabs.count == expectedTabs,
              detail: silent.isEmpty ? "\(report.tabs.count)/\(report.tabs.count)"
                                     : "缺：\(silent.map(\.title).joined(separator: ", "))")

        // 型別映射如果壞了，所有東西都會掉進 other，而畫面完全正常。
        let withBytes = ResourceType.allCases.filter { (report.bytesByType[$0] ?? 0) > 0 }
        check("型別映射不是全部掉進 other", withBytes.count >= 3,
              detail: withBytes.map(\.rawValue).joined(separator: "／"))

        // 第一方判定的反向守衛：如果規則錯成「全部都是第三方」，
        // 第三方佔比會變成 100%，而那個數字看起來很有說服力。
        let allThirdParty = report.tabs.filter { $0.bytes > 0 && $0.thirdPartyBytes >= $0.bytes }
        check("每個分頁都有第一方用量（不是全部被判成第三方）",
              allThirdParty.isEmpty && report.tabs.count == expectedTabs,
              detail: allThirdParty.isEmpty ? "全部有第一方用量"
                                            : allThirdParty.map(\.title).joined(separator: ", "))

        let ordered = zip(report.slowest, report.slowest.dropFirst())
            .allSatisfy { $0.durationMS >= $1.durationMS }
        check("最慢資源有 5 條而且按耗時遞減", report.slowest.count == 5 && ordered,
              detail: report.slowest.map { String(format: "%.0f", $0.durationMS) }
                .joined(separator: "／"))
        // TTFB 有沒有真的被填進去？不驗這一條，它就只是裝飾 —— 不存在的欄位
        // 與「全部都是 nil」在畫面上長得一樣（都是「TTFB —」）。
        let withTTFB = report.slowest.filter { $0.ttfbMS != nil }
        check("最慢資源多數有 TTFB（代表 OnResourceResponse 真的被呼叫）",
              withTTFB.count >= 3,
              detail: "\(withTTFB.count)/\(report.slowest.count) 條有")
        check("TTFB 不會大於總耗時",
              report.slowest.allSatisfy { ($0.ttfbMS ?? 0) <= $0.durationMS + 1 },
              detail: report.slowest.compactMap { $0.ttfbMS.map { String(format: "%.0f", $0) } }
                .joined(separator: "／"))

        check("最慢資源都有正的耗時",
              report.slowest.count == 5 && report.slowest.allSatisfy { $0.durationMS > 0 })

        let dirty = report.slowest.filter { $0.url.contains("?") || $0.url.contains("#") }
        check("報告裡的網址全部消毒過（沒有 query／fragment）",
              dirty.isEmpty && report.slowest.count == 5,
              detail: dirty.isEmpty ? "\(report.slowest.count) 條全部乾淨"
                                    : dirty.first?.url ?? "")
    }

    // MARK: - 報告

    private static func buildReport() -> ResourceReport {
        let snapshot = ObservationSampler.shared.current()
        let processes = snapshot.processes.map {
            ProcessResource(pid: $0.pid, role: $0.role,
                            cpuPercent: $0.cpuPercent,
                            footprintBytes: $0.footprintBytes)
        }
        let tabs = controller!.debugTabs.map {
            TabIdentity(id: $0.id, browserID: $0.browserIdentifier, title: $0.title)
        }
        let mapping = Observation.rendererPIDsByBrowser
        everMapped.formUnion(mapping.keys)
        return ResourceAttribution.build(tabs: tabs,
                                         mapping: mapping,
                                         processes: processes,
                                         previouslyMapped: everMapped)
    }

    private static func printHandshakeSummary() {
        print("")
        print("[obs] 握手訊息 = \(Observation.handshakeMessageCount)"
              + "，browser id 不一致 = \(Observation.handshakeMismatchCount)"
              + "，映射表 = \(Observation.rendererPIDsByBrowser.count) 個 browser")
    }

    private static func printResourceTable(_ report: ResourceReport, label: String) {
        let snapshot = ObservationSampler.shared.current()
        print("")
        let cost = snapshot.cost
        print("[obs] \(label)（樣本 \(snapshot.tickCount) 個；取樣耗時 中位 "
              + String(format: "%.1fms", cost.medianMilliseconds)
              + "／p95 " + String(format: "%.1fms", cost.p95Milliseconds)
              + "／最大 " + String(format: "%.1fms", cost.maxMilliseconds)
              + "／平均 " + String(format: "%.1fms", cost.averageMilliseconds) + "）")
        print("        #  CPU%      RSS        進程  狀態      分頁")
        for (rank, row) in report.rankedByCPU().enumerated() {
            let cpu = row.cpuPercent.map { String(format: "%6.1f", $0) } ?? "     —"
            let memory = (row.footprintBytes.map { formatByteCount($0) } ?? "—")
                .padding(toLength: 9, withPad: " ", startingAt: 0)
            let shared = row.isShared ? "（共用）" : ""
            print("        \(rank + 1)  \(cpu)  \(memory)"
                  + "  \(row.processCount)     "
                  + row.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                  + "  \(row.title.prefix(34))\(shared)")
        }

        let unattributed = report.unattributed
        print("        未歸屬 renderer：\(unattributed.rendererPIDs.count) 個，"
              + formatByteCount(unattributed.rendererBytes)
              + "；GPU \(formatByteCount(unattributed.gpuBytes))"
              + "；network \(formatByteCount(unattributed.networkBytes))"
              + "；storage \(formatByteCount(unattributed.storageBytes))")
        print("        renderer 合計 \(formatByteCount(report.allRendererBytes))"
              + "（已歸因 \(formatByteCount(report.attributedRendererBytes))"
              + " + 未歸屬 \(formatByteCount(unattributed.rendererBytes))）"
              + "  一致=\(report.isConsistent ? "是" : "否")")
    }

    private static func printHelperRoles() {
        let helpers = ProcessSampler.bundleProcesses()
        var roles: [String: Int] = [:]
        for helper in helpers {
            roles[ProcessSampler.role(pid: helper.pid).rawValue, default: 0] += 1
        }
        print("")
        print("[obs] helper 角色："
              + roles.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    }

    private static func printKindCounts() {
        guard let content = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            print("[obs] 讀不到 \(logPath)")
            return
        }
        var counts: [String: Int] = [:]
        for line in content.split(separator: "\n") {
            guard let range = line.range(of: "kind=") else { continue }
            let kind = line[range.upperBound...].split(separator: " ").first.map(String.init) ?? "?"
            counts[kind, default: 0] += 1
        }
        if !counts.isEmpty {
            print("[obs] 握手種類："
                  + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        }
    }

    // MARK: - 斷言

    private static func checkHandshake(_ report: ResourceReport) {
        check("renderer 有送握手訊息回來", Observation.handshakeMessageCount > 0,
              detail: "訊息數 \(Observation.handshakeMessageCount)")
        check("沒有 browser id 不一致的訊息", Observation.handshakeMismatchCount == 0,
              detail: "\(Observation.handshakeMismatchCount) 條被丟棄")

        let withPIDs = report.tabs.filter { $0.processCount > 0 }
        check("每個 tab 都對到至少一個 pid", withPIDs.count == report.tabs.count,
              detail: "\(withPIDs.count)/\(report.tabs.count)")
    }

    private static func checkAttribution(_ report: ResourceReport) {
        let snapshot = ObservationSampler.shared.current()
        let rendererPIDs = Set(snapshot.processes.filter { $0.role == "renderer" }.map(\.pid))
        let reportedPIDs = Set(Observation.rendererPIDsByBrowser.values.joined())
        let unknown = reportedPIDs.subtracting(rendererPIDs)
        check("回報的 pid 全部是真實存在的 renderer", unknown.isEmpty,
              detail: unknown.isEmpty ? "\(reportedPIDs.count) 個全部命中"
                                      : "找不到：\(unknown.sorted())")

        // 這是 C1 的核心不變式。漏算與重複算都會令它變 false。
        check("歸因總和 = renderer 總和", report.isConsistent,
              detail: "\(formatByteCount(report.attributedRendererBytes))"
                    + " + \(formatByteCount(report.unattributed.rendererBytes))"
                    + " = \(formatByteCount(report.allRendererBytes))")

        let measured = report.tabs.filter { $0.footprintBytes != nil }
        check("每個 tab 都有 RSS 讀數", measured.count == report.tabs.count,
              detail: "\(measured.count)/\(report.tabs.count)")

        let tiny = report.tabs.filter { ($0.footprintBytes ?? 0) < 1_048_576 }
        check("沒有 tab 的 RSS 小得可疑（< 1MB 通常是量錯了）", tiny.isEmpty,
              detail: tiny.isEmpty ? "全部 ≥ 1MB" : tiny.map(\.title).joined(separator: ", "))

        let noCPU = report.tabs.filter { $0.cpuPercent == nil }
        check("過了兩個樣本之後每個 tab 都有 CPU%", noCPU.isEmpty,
              detail: noCPU.isEmpty ? "全部有" : "缺：\(noCPU.map(\.title).joined(separator: ", "))")
    }

    private static func checkSamplingCost() {
        let snapshot = ObservationSampler.shared.current()
        let cost = snapshot.cost
        check("取樣有真的在跑（≥ 3 個樣本）", snapshot.tickCount >= 3,
              detail: "\(snapshot.tickCount) 個")

        // 判斷標準是**每秒平均成本**，不是最大單次。全掃那一次的代價與系統上
        // 有多少進程成正比（實測 24–105ms），每 15 秒才一次；其餘 tick 約 0.4ms。
        // 用最大值判斷會把 1/15 的尖峰當成常態。
        check("取樣平均成本 < 10ms／秒（< 1% 一個核心）",
              cost.averageMilliseconds < 10,
              detail: String(format: "平均 %.1fms", cost.averageMilliseconds))

        check("平穩時幾乎免費（中位 < 2ms）", cost.medianMilliseconds < 2,
              detail: String(format: "中位 %.1fms", cost.medianMilliseconds))

        // 災難守衛：任何一次超過 250ms 都代表掃描出了問題（例如進程數暴增）。
        check("沒有離譜的尖峰（< 250ms）", cost.maxMilliseconds < 250,
              detail: String(format: "最大 %.1fms", cost.maxMilliseconds))
    }

    // MARK: - 輸出

    private static func check(_ label: String, _ passed: Bool, detail: String? = nil) {
        let suffix = detail.map { "（\($0)）" } ?? ""
        print("  \(passed ? "PASS" : "FAIL")  \(label)\(suffix)")
        if !passed {
            failures.append(label)
        }
    }

    private static func finish() {
        ObservationSampler.shared.stop()
        try? FileManager.default.removeItem(atPath: sentinelPath)
        print("")
        if failures.isEmpty {
            print("結果：PASS（M2 C0＋C1＋C2）")
            exit(0)
        }
        print("結果：FAIL —— \(failures.joined(separator: "、"))")
        exit(2)
    }

    // MARK: - 排程

    /// 用編號 + `switch`（不是函式陣列）：主執行緒隔離的函式塞進 `[() -> Void]`
    /// 會被型別檢查拒絕，而錯誤訊息完全指不到真正的原因。M1 C4 撞過一次。
    private static func advance() {
        let index = stepIndex
        stepIndex += 1
        switch index {
        case 0: openTabs()
        case 1: firstSample()
        case 2: networkAccounting()
        case 3: softReload()
        case 4: hardReload()
        case 5: killRenderer()
        case 6: verifyAfterKill()
        case 7: closeTabAndVerify()
        default: finish()
        }
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated(body)
        }
    }
}
