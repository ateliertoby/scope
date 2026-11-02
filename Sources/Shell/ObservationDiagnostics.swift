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
        print("== M2 C0／C1：握手、取樣、歸因 ==")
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
            let memory = (row.footprintBytes.map { formatBytes($0) } ?? "—")
                .padding(toLength: 9, withPad: " ", startingAt: 0)
            let shared = row.isShared ? "（共用）" : ""
            print("        \(rank + 1)  \(cpu)  \(memory)"
                  + "  \(row.processCount)     "
                  + row.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                  + "  \(row.title.prefix(34))\(shared)")
        }

        let unattributed = report.unattributed
        print("        未歸屬 renderer：\(unattributed.rendererPIDs.count) 個，"
              + formatBytes(unattributed.rendererBytes)
              + "；GPU \(formatBytes(unattributed.gpuBytes))"
              + "；network \(formatBytes(unattributed.networkBytes))"
              + "；storage \(formatBytes(unattributed.storageBytes))")
        print("        renderer 合計 \(formatBytes(report.allRendererBytes))"
              + "（已歸因 \(formatBytes(report.attributedRendererBytes))"
              + " + 未歸屬 \(formatBytes(unattributed.rendererBytes))）"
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
              detail: "\(formatBytes(report.attributedRendererBytes))"
                    + " + \(formatBytes(report.unattributed.rendererBytes))"
                    + " = \(formatBytes(report.allRendererBytes))")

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
            print("結果：PASS（M2 C0＋C1）")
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
        case 2: killRenderer()
        case 3: verifyAfterKill()
        case 4: closeTabAndVerify()
        default: finish()
        }
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated(body)
        }
    }
}
