import AppKit
import CEFContent

/// M2 C0 的量測台：renderer 握手成不成立。
///
/// 這一輪只回答一個問題，而且必須用證據回答：
///
/// | 問題 | 為什麼不能靠讀文件 |
/// |---|---|
/// | renderer 真的會送訊息回來嗎 | CEF 的文件沒有承諾 `OnBrowserCreated` 的時機，main frame 可能還不存在 |
/// | 送來的 `getpid()` 真的是 renderer 進程嗎 | 這是整個歸因的地基。錯了之後所有數字都對得上「某個進程」，只是不是你要的那個 |
/// | 同 site 兩個 tab 會否共用一個 renderer | 決定攤分規則（M2 D2）要簡單還是複雜 |
/// | 一個 tab 有幾個 renderer | OOPIF 的實際數量，決定 UI 要不要顯示「共用」 |
///
/// 斷言刻意分成「產品對不對」與「我知唔知」兩類：後者用 `INFO` 印出來，
/// 不計入成敗 —— 例如「同 site 沒有共用」不是 bug，是會改變設計的事實。
@MainActor
enum ObservationDiagnostics {

    // MARK: - 設定

    /// 用 soak 那份站清單的前 4 個，再加一個重複的 site。
    ///
    /// 重複的那個是關鍵：它是唯一能驗「兩個 tab 共用一個 renderer」的場景，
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
    private static var observations: [TabObservation] = []

    private struct TabObservation {
        let index: Int
        let title: String
        let host: String
        let browserID: Int
        let pids: [Int32]
    }

    // MARK: - 入口

    /// `SCOPE_OBS_TEST=1`
    static func scheduleIfRequested() {
        guard ProcessInfo.processInfo.environment["SCOPE_OBS_TEST"] != nil else {
            return
        }
        prepareLog()
        waitForWindow(attempt: 0)
    }

    /// 開一個 sentinel 檔控制兩側的 log，並清掉上一輪的殘留。
    ///
    /// 用檔案而不是環境變數：Chromium 啟動子進程時的環境由它自己決定，
    /// 我們的變數不會傳到 renderer（M1 已實測）。sentinel 是兩邊都讀得到的
    /// 唯一共同語言。
    private static func prepareLog() {
        try? FileManager.default.removeItem(atPath: logPath)
        FileManager.default.createFile(atPath: sentinelPath, contents: Data())
        Observation.resetHandshake()
    }

    private static func waitForWindow(attempt: Int) {
        guard attempt < 120 else {
            print("[obs] 等不到視窗，放棄")
            exit(2)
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
        print("== M2 C0：renderer 握手 ==")
        print("[obs] 每個 tab 一個 site，最後一個 tab 重複第一個（驗共用 renderer）")
        for (index, site) in sites.enumerated() {
            print("        \(index): \(site)")
        }
        advance()
    }

    private static func openTabs() {
        // 第一個 tab 已經存在（新分頁頁面），直接導航；其餘開新的。
        let first = URL(string: sites[0])!
        controller!.debugLoad(first)
        for raw in sites.dropFirst() {
            guard let url = URL(string: raw) else { continue }
            controller!.openNewTab(url: url)
        }
        print("[obs] 已開 \(controller!.tabCount) 個分頁，等 15 秒讓握手與載入完成…")
        after(15.0) { collect() }
    }

    private static func collect() {
        let snapshot = Observation.rendererPIDsByBrowser
        let liveRenderers = ProcessSampler.renderers()
        let livePIDs = Set(liveRenderers.map(\.pid))

        print("")
        print("[obs] 握手訊息 = \(Observation.handshakeMessageCount)"
              + "，browser id 不一致 = \(Observation.handshakeMismatchCount)")
        print("[obs] 活著的 renderer 進程 = \(liveRenderers.count)"
              + "：\(liveRenderers.map(\.pid).sorted().map(String.init).joined(separator: ", "))")

        observations = controller!.debugTabs.map { tab in
            let pids = snapshot[tab.browserIdentifier] ?? []
            return TabObservation(index: tab.index,
                                  title: tab.title,
                                  host: URL(string: tab.url)?.host() ?? tab.url,
                                  browserID: tab.browserIdentifier,
                                  pids: pids)
        }

        print("")
        print("[obs] tab → browser id → pid")
        for observation in observations {
            let pidText = observation.pids.isEmpty
                ? "（冇 pid）"
                : observation.pids.map(String.init).joined(separator: ", ")
            print("        #\(observation.index) bid=\(observation.browserID)"
                  + " pid=[\(pidText)]  \(observation.host)  — \(observation.title)")
        }

        print("")
        print("[obs] 握手 log 的種類分佈（分辨是哪個回呼送出的）")
        printKindCounts()

        print("")
        runChecks(livePIDs: livePIDs, rendererCount: liveRenderers.count)
        finish()
    }

    /// 由 log 統計 `kind=…`。這是「OnBrowserCreated 到底送不送得出去」的直接證據。
    ///
    /// 送不出去（`sent=0`）不代表握手失敗 —— 代表那個時機太早，要改用
    /// `OnContextCreated`。兩種情況的處置完全不同，所以必須分開看。
    private static func printKindCounts() {
        guard let content = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            print("        （讀不到 \(logPath)）")
            return
        }
        var counts: [String: Int] = [:]
        var sentZero: [String: Int] = [:]
        for line in content.split(separator: "\n") {
            guard let range = line.range(of: "kind=") else { continue }
            let rest = line[range.upperBound...]
            let kind = rest.split(separator: " ").first.map(String.init) ?? "?"
            counts[kind, default: 0] += 1
            if line.contains("sent=0") {
                sentZero[kind, default: 0] += 1
            }
        }
        if counts.isEmpty {
            print("        （log 裡沒有任何 kind=，代表訊息從未送出）")
            return
        }
        for kind in counts.keys.sorted() {
            print("        \(kind): \(counts[kind]!) 條"
                  + (sentZero[kind].map { "（其中 \($0) 條 sent=0）" } ?? ""))
        }
    }

    // MARK: - 斷言

    private static func runChecks(livePIDs: Set<Int32>, rendererCount: Int) {
        check("renderer 有送握手訊息回來", Observation.handshakeMessageCount > 0,
              detail: "訊息數 \(Observation.handshakeMessageCount)")

        check("沒有 browser id 不一致的訊息", Observation.handshakeMismatchCount == 0,
              detail: "\(Observation.handshakeMismatchCount) 條被丟棄")

        let withPIDs = observations.filter { !$0.pids.isEmpty }
        check("每個 tab 都對到至少一個 pid", withPIDs.count == observations.count,
              detail: "\(withPIDs.count)/\(observations.count)")

        // 這一條是整份計劃的地基：如果回報的 pid 不在 renderer 清單裡，
        // 那些數字量的就是別的進程（例如 browser 自己），而它看起來完全合理。
        let reported = Set(observations.flatMap(\.pids))
        let unknown = reported.subtracting(livePIDs)
        check("回報的 pid 全部是真實存在的 renderer", unknown.isEmpty,
              detail: unknown.isEmpty
                ? "\(reported.count) 個全部命中"
                : "找不到：\(unknown.sorted())")

        // 不同 site 的 tab 應該各有自己的 renderer（site isolation）。
        let distinctSites = observations.filter { site in
            observations.first(where: { $0.host == site.host })?.index == site.index
        }
        let distinctPIDs = Set(distinctSites.flatMap(\.pids))
        check("不同 site 的 tab 用不同的 renderer",
              distinctSites.count >= 2 && distinctPIDs.count >= distinctSites.count,
              detail: "\(distinctSites.count) 個不同 site、\(distinctPIDs.count) 個 pid")

        // 「同 site 共用」不是對錯，是事實 —— 它決定 D2 的攤分規則。
        let sameSite = observations.filter { $0.host == observations.first?.host }
        if sameSite.count >= 2 {
            let shared = Set(sameSite[0].pids).intersection(Set(sameSite[1].pids))
            note("同 site 的 \(sameSite.count) 個 tab 共用 pid："
                 + (shared.isEmpty ? "沒有（各自獨立）" : shared.sorted().map(String.init).joined(separator: ", ")))
        }

        let unreported = livePIDs.subtracting(reported)
        note("活著但沒有歸屬的 renderer：\(unreported.count) 個"
             + (unreported.isEmpty ? "" : " \(unreported.sorted())")
             + "（可能是預載／spare renderer，C1 要決定怎麼顯示）")

        note("renderer 進程總數 \(rendererCount)，tab 數 \(observations.count)"
             + "，比例 \(String(format: "%.1f", Double(rendererCount) / Double(max(observations.count, 1))))")

        // R1：加了 CefApp 之後，其他 helper 都要照樣活著。
        //
        // 判準用 argv 的 `--type=`，不是 bundle 名。實測 GPU 是由**無後綴**的
        // helper 起的（324 次全部如此，`(GPU).app` 一次都沒被 exec），
        // 用 bundle 名判斷會得到「GPU 不存在」這個錯誤結論。
        let helpers = ProcessSampler.bundleProcesses()
        print("")
        print("[obs] helper 進程（角色由 argv 判斷）")
        for helper in helpers.sorted(by: { $0.pid < $1.pid }) {
            print("        pid=\(helper.pid) role=\(ProcessSampler.role(pid: helper.pid).rawValue)"
                  + "  \(formatBytes(helper.footprintBytes))  \(helper.shortName)")
        }

        let roles = Dictionary(grouping: helpers, by: { ProcessSampler.role(pid: $0.pid).rawValue })
            .mapValues(\.count)
        check("GPU 進程活著（加 CefApp 沒有拖累其他 helper）", (roles["gpu"] ?? 0) > 0,
              detail: "角色分佈 \(roles.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        check("network service 活著", (roles["network"] ?? 0) > 0,
              detail: "network=\(roles["network"] ?? 0)")
        check("這一輪沒有 renderer 非正常結束",
              CEFEngine.rendererTerminations == 0,
              detail: "\(CEFEngine.rendererTerminations) 次")

        // 交叉檢查：bundle 名判斷 vs argv 判斷，兩者應該指向同一批 renderer。
        // 不一致就代表其中一個判準錯了，而錯的那個會令所有記憶體數字偏移。
        let pathRenderers = Set(helpers.filter { $0.path.contains("Helper (Renderer)") }.map(\.pid))
        let roleRenderers = Set(helpers.filter { ProcessSampler.role(pid: $0.pid) == .renderer }.map(\.pid))
        check("兩種 renderer 判準一致", pathRenderers == roleRenderers,
              detail: pathRenderers == roleRenderers
                ? "\(pathRenderers.count) 個"
                : "bundle 名 \(pathRenderers.sorted())、argv \(roleRenderers.sorted())")
    }

    // MARK: - 輸出

    private static func check(_ label: String, _ passed: Bool, detail: String? = nil) {
        let suffix = detail.map { "（\($0)）" } ?? ""
        print("  \(passed ? "PASS" : "FAIL")  \(label)\(suffix)")
        if !passed {
            failures.append(label)
        }
    }

    /// 不是成敗，是「量到的事實」。刻意與 PASS/FAIL 分開，避免把觀察當結論。
    private static func note(_ text: String) {
        print("  INFO  \(text)")
    }

    private static func finish() {
        try? FileManager.default.removeItem(atPath: sentinelPath)
        print("")
        if failures.isEmpty {
            print("結果：PASS（M2 C0：握手成立）")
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
        default: finish()
        }
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated(body)
        }
    }
}
