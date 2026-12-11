import AppKit
import Browser
import CEFContent
import Content

/// 休眠與還原診斷：renderer 是否真的退出、主執行緒停頓、一次只休眠一個、快照是否離開那一刻的那一頁。
/// `CGWindowListCreateImage` 截的是視窗，所以用紅頁／藍頁分辨有沒有截到隔壁分頁。
/// 用法：`SCOPE_HIB_TEST=guards|budget|… SCOPE_HIB_OFF=0 SCOPE_HIB_AFTER=0 SCOPE_HIB_SCAN=0.3`
@MainActor
enum HibernationDiagnostics {

    private enum Mode: String {
        case guards
        case budget
        case wake
        case guards2
        case all

        /// 回歸總表用這個字串對齊，改名要同步改 `scripts/hibernate-test.sh` 的 stage 清單。
        var label: String {
            switch self {
            case .guards: return "C3 動作與快照"
            case .budget: return "C3 記憶體與停頓"
            case .wake: return "C4 還原"
            case .guards2: return "C5 七個守衛"
            case .all: return "C3 動作＋記憶體"
            }
        }
    }

    static var controller: BrowserWindowController?
    private static var failures = 0
    /// 跑過幾條斷言。`hibernate-test.sh` 會獨立重數 `PASS` 行，用來抓提早結束的診斷。
    private static var assertions = 0
    private static var mode: Mode = .all
    private static var heartbeat: Heartbeat?
    /// 每次還原的「可互動」毫秒數。
    private static var wakeSamples: [Double] = []
    /// 還原循環幾次（`SCOPE_WAKE_CYCLES`，預設 10）。加大可分辨線性增長（漏）與遞減（配置器未還給 OS）。
    private static var wakeCycles = 10
    private static var wakeFootprintBefore: UInt64 = 0
    private static var wakeSubviewsBefore = 0

    static func scheduleIfRequested() {
        guard let value = ProcessInfo.processInfo.environment["SCOPE_HIB_TEST"] else { return }
        switch value {
        case "guards": mode = .guards
        case "budget": mode = .budget
        case "wake": mode = .wake
        case "guards2": mode = .guards2
        case "1", "all", "": mode = .all
        default:
            if Double(value) != nil { mode = .all }
            else {
                print("[hib] 未知的 SCOPE_HIB_TEST=\(value)（guards／budget／all）")
                return
            }
        }
        let delay = ProcessInfo.processInfo.environment["SCOPE_HIB_TEST_AFTER"]
            .flatMap(Double.init) ?? 2.5
        if let cycles = ProcessInfo.processInfo.environment["SCOPE_WAKE_CYCLES"]
            .flatMap(Int.init), cycles > 0 {
            wakeCycles = cycles
        }
        print("== M3 休眠診斷：\(mode.rawValue)（\(mode.label)）==")
        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { start() }
        }
    }

    private static func start() {
        guard let candidate = WindowManager.shared.primaryController else {
            print("[hib] 沒有 primary controller —— 視窗未建立")
            exit(2)
        }
        controller = candidate
        // 前提是休眠開著、門檻 0、掃描很快；不成立就即時講清楚，不要等到一堆假紅。
        if !candidate.hibernation.isEnabled {
            print("FAIL  診斷：休眠被 SCOPE_HIB_OFF 關掉了 —— 這個台需要 SCOPE_HIB_OFF=0")
            exit(3)
        }
        if ProcessInfo.processInfo.environment["SCOPE_HIB_DIR"] == nil {
            // 沒有指去暫存目錄的話，「關分頁刪檔」會動到使用者的檔案。
            print("[hib] 注意：沒有設 SCOPE_HIB_DIR，快照會寫進預設目錄")
        }
        switch mode {
        case .guards: runGuards { finish() }
        case .budget: runBudget { finish() }
        case .wake: runWake { finish() }
        case .guards2: runGuards2 { finish() }
        // `all` 刻意不包含 `wake`：兩者的分頁數與守衛設定互相干擾，要分兩次啟動 app。
        case .all: runGuards { runBudget { finish() } }
        }
    }

    // MARK: - 守衛與降級路徑

    private static func runGuards(_ done: @escaping () -> Void) {
        guard let c = controller else { return done() }

        // 先用嚴格模式擋住休眠，免得分頁在檢查之前就睡著。
        c.debugUseStrictGuards()

        let red = writePage("scope-hib-red.html", background: "rgb(255,0,0)", title: "Hib Red")
        let blue = writePage("scope-hib-blue.html", background: "rgb(0,0,255)", title: "Hib Blue")

        c.debugCloseAllTabs()
        c.debugOpenTabs(urls: [red])
        waitUntilLoaded(count: 1) {
            // 等紅頁真的畫好才開下一個分頁：`didFinishLoad` 不等於第一幀，太早會截到淡入中的畫面。
            waitForContentColour((255, 0, 0), label: "紅頁第一幀") {
                c.debugOpenTabs(urls: [blue])
                waitUntilLoaded(count: 2) {
                    waitForContentColour((0, 0, 255), label: "藍頁第一幀") {
                        // 紅頁離開前台（截圖 1），藍頁留在背景。
                        c.debugActivate(index: 0)
                        waitForContentColour((255, 0, 0), label: "紅頁回到前台") {
                            checkFrameColours(redTab: 0, blueTab: 1)
                            guardsFindBar(red: red, done: done)
                        }
                    }
                }
            }
        }
    }

    /// 等到內容區中央真的是那個顏色。這只是準備，失敗由之後的快照斷言報告。
    private static func waitForContentColour(_ expect: (Int, Int, Int),
                                             label: String,
                                             timeout: TimeInterval = 8,
                                             _ next: @escaping () -> Void) {
        guard let c = controller, let window = c.window,
              let surface = c.debugActiveCEFSurface,
              let content = surface.debugContentResponderView else {
            print("  [hib] 注意：\(label) 拿不到內容區，直接繼續")
            return next()
        }
        let deadline = Date().addingTimeInterval(timeout)
        var attempts = 0

        func attempt() {
            attempts += 1
            if let image = SnapshotCapture.capture(window: window, content: content),
               let pixel = centrePixel(of: image), matches(pixel, expect) {
                print("  [hib] \(label)：第 \(attempts) 次量到 \(describe(pixel))")
                return next()
            }
            if Date() > deadline {
                print("  [hib] 注意：\(label) 等了 \(timeout)s 仍未見到期待顏色，直接繼續")
                return next()
            }
            after(0.1, attempt)
        }
        attempt()
    }

    private static func centrePixel(of image: CGImage) -> (r: Int, g: Int, b: Int)? {
        let width = image.width, height = image.height
        guard width > 1, height > 1,
              let centre = image.cropping(to: CGRect(x: width / 2, y: height / 2,
                                                     width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1,
                                      bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(centre, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return ok ? (Int(bytes[0]), Int(bytes[1]), Int(bytes[2])) : nil
    }

    private static func checkFrameColours(redTab: Int, blueTab: Int) {
        guard let c = controller else { return }
        let tabs = c.debugHibernationTabs
        guard tabs.count > max(redTab, blueTab) else {
            check(false, "快照：兩個分頁都在（現在 \(tabs.count) 個）")
            return
        }
        let redID = tabs[redTab].id
        let blueID = tabs[blueTab].id

        let redPixel = c.debugHibernationFramePixel(for: redID)
        let bluePixel = c.debugHibernationFramePixel(for: blueID)
        print("  [hib] 紅頁快照中心 = \(describe(redPixel))、藍頁 = \(describe(bluePixel))")

        check(matches(redPixel, (255, 0, 0)),
              "快照：紅頁離開前台時截到紅色（現在 \(describe(redPixel))）")
        check(matches(bluePixel, (0, 0, 255)),
              "快照：藍頁離開前台時截到藍色（現在 \(describe(bluePixel))）—— 不是隔壁那一頁")
    }

    private static func guardsFindBar(red: URL, done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        // 由這裡開始假設未能回答的守衛是安全的，否則沒有分頁可以休眠。
        c.debugAssumeUnansweredGuardsSafe()
        // 藍頁開著 find bar，然後切到背景。
        c.debugActivate(index: 1)
        c.debugShowFindBar()
        c.debugTypeInFindBar("scope")
        after(0.4) {
            c.debugActivate(index: 0)
            let tabs = c.debugHibernationTabs
            guard tabs.count > 1 else { return done() }
            let blueID = tabs[1].id

            after(1.5) {
                let current = c.debugHibernationTabs
                let blueTab = current.first { $0.id == blueID }
                check(blueTab?.surfaceKind == "cef",
                      "守衛：find bar 開著的分頁沒有被休眠（現在 \(blueTab?.surfaceKind ?? "nil")）")
                check(blueTab?.keepReason == .guardBlocked(.findBar, .unsafe),
                      "守衛：理由就是 findBar（現在 \(String(describing: blueTab?.keepReason))）")
                check(current.first?.surfaceKind == "cef",
                      "守衛：前景分頁永遠不會被休眠")

                // 對照：關掉 find bar 之後要休眠。
                c.debugActivate(index: 1)
                c.debugCloseFindBar()
                c.debugActivate(index: 0)
                waitUntilDormant(1, timeout: 8) { ok in
                    check(ok, "守衛對照：find bar 關掉之後，藍頁休眠了")
                    guardsDownload(red: red, done: done)
                }
            }
        }
    }

    private static func guardsDownload(red: URL, done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        // 丟掉第三個分頁的快照，模擬「離開前台時截不到圖」的降級路徑。
        c.debugOpenTabs(urls: [red.appendingPathComponent("?third")])
        after(1.2) {
            let tabs = c.debugHibernationTabs
            guard let third = tabs.last, tabs.count == 3 else {
                check(false, "守衛：第三個分頁建立了（現在 \(tabs.count) 個）")
                return guardsFinish(done: done)
            }
            // 下載要在切走之前開始，否則分頁會在幾十毫秒內先被休眠。
            let downloadID = c.debugBeginFakeDownload(tabID: third.id)
            print("  [hib] 假下載 id=\(downloadID)（tab \(third.id.uuidString.prefix(8)))）")
            c.debugActivate(index: 0)
            after(0.4) {
                c.debugDropFrame(for: third.id)
                checkNoSnapshot(tabID: third.id)
                downloadGuard(c: c, third: third, downloadID: downloadID, red: red, done: done)
            }
        }
    }

    private static func downloadGuard(c: BrowserWindowController,
                                      third: BrowserWindowController.DebugHibernationTab,
                                      downloadID: UInt32,
                                      red: URL,
                                      done: @escaping () -> Void) {

            after(1.5) {
                let current = c.debugHibernationTabs
                let still = current.first { $0.id == third.id }
                check(still?.surfaceKind == "cef",
                      "守衛：下載中的分頁沒有被休眠（現在 \(still?.surfaceKind ?? "nil")）")
                check(still?.keepReason == .guardBlocked(.activeDownload, .unsafe),
                      "守衛：理由就是 activeDownload（現在 \(String(describing: still?.keepReason))）")

                c.debugEndFakeDownload(id: downloadID)
                waitUntilDormant(2, timeout: 8) { ok in
                    check(ok, "守衛對照：下載結束之後，背景分頁休眠了")
                    let after = c.debugHibernationTabs
                    let dormant = after.first { $0.id == third.id }
                    check(dormant?.surfaceKind == "card",
                          "降級：冇快照的分頁仍然休眠，用文字卡片（現在 \(dormant?.surfaceKind ?? "nil")）")
                    check(dormant?.state?.snapshotName == nil,
                          "降級：state.snapshotName 是 nil，不是一個不存在的檔名")
                    check(after.first(where: { $0.isActive })?.surfaceKind == "cef",
                          "前景分頁仍然有引擎")
                    guardsFinish(done: done)
                }
            }
    }

    private static func guardsFinish(done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        let stats = c.debugHibernationStats
        print("  [hib] 掃描 \(stats.scans) 次、休眠 \(stats.hibernated) 次、失敗 \(stats.failed) 次")
        check(stats.hibernated >= 2, "動作：至少兩個分頁真的休眠了（\(stats.hibernated)）")
        check(stats.failed == 0, "動作：沒有失敗（\(stats.failed)）")
        check(stats.maxConcurrent == 1, "佇列：同時最多一個（現在 \(stats.maxConcurrent)）")
        done()
    }

    private static func checkNoSnapshot(tabID: UUID) {
        guard let c = controller else { return }
        let tab = c.debugHibernationTabs.first { $0.id == tabID }
        // 背景開的分頁沒有在前台出現過，有快照就代表截到了別的分頁。
        check(tab?.frameBytes == 0,
              "快照：背景開的分頁沒有快照（現在 \(tab?.frameBytes ?? -1) bytes）")
    }

    // MARK: - 記憶體與停頓

    private static func runBudget(_ done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        // 載入期間保持嚴格，否則先載完的分頁會在量 before 之前睡著。
        c.debugUseStrictGuards()

        let urls = budgetURLs()
        guard urls.count >= 3 else {
            check(false, "預算：需要 3 個不同來源的網址（現在 \(urls.count) 個）")
            return done()
        }
        print("  [hib] 預算：\(urls.map(\.absoluteString).joined(separator: " "))")

        c.debugCloseAllTabs()
        // 逐個開，等 browser 建立好才開下一個：`CreateBrowser` 是非同步的，
        // 太早切走會跳過截圖，令那個分頁沒有快照。
        openPaced(urls) {
            waitUntilLoaded(count: urls.count, timeout: 40) {
            // 載入完成之後仍在填 cache，等它靜下來。
            after(6.0) {
                    c.debugActivate(index: 0)
                    after(0.8) {
                        measureAndHibernate(urls: urls, done: done)
                    }
                }
            }
        }
    }

    private static func openPaced(_ urls: [URL], index: Int = 0, done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        guard index < urls.count else { return done() }
        c.debugOpenTabs(urls: [urls[index]])
        poll(timeout: 30, until: {
            let tabs = c.debugTabs
            return tabs.count == index + 1
                && !tabs[index].isLoading
                && tabs[index].browserIdentifier != 0
        }, then: { ok in
            if !ok {
                check(false, "準備：第 \(index + 1) 個分頁的 browser 建立了（現在 \(c.debugTabs.last?.browserIdentifier ?? 0)）")
            }
            after(0.4) { openPaced(urls, index: index + 1, done: done) }
        })
    }

    private static func measureAndHibernate(urls: [URL], done: @escaping () -> Void) {
        guard let c = controller else { return done() }

        let before = c.debugHibernationTabs
        let beforeRenderers = rendererPIDs()
        let beforeFootprint = helperFootprint()
        print(String(format: "[hib] 休眠前：分頁 %d、renderer %d 個（%@）、helper 合計 %.1f MB",
                     before.count, beforeRenderers.count,
                     beforeRenderers.map(String.init).joined(separator: ","),
                     Double(beforeFootprint) / 1048576))
        for tab in before {
            print("  [hib]   \(tab.surfaceKind) \(tab.rendererPIDs) \(tab.title.prefix(24))")
        }

        let distinct = Set(before.compactMap { $0.rendererPIDs.first })
        check(distinct.count >= 3,
              "預算：3 個分頁有 3 個不同的 renderer（現在 \(distinct.count) 個）—— 否則「關掉兩個」量不到")

        let baseHibernated = c.debugHibernationStats.hibernated

        c.debugAssumeUnansweredGuardsSafe()

        // 心跳在休眠開始之前啟動，才量得到掃描本身的停頓。
        let beat = Heartbeat()
        beat.start()
        heartbeat = beat

        waitUntilDormant(2, timeout: 30) { ok in
            check(ok, "預算：兩個背景分頁休眠了（現在 \(c.debugDormantCount) 個）")
            // 進程死亡是非同步的，等一拍再量。
            after(2.5) {
                beat.stop()
                heartbeat = nil
                report(before: before, beforeRenderers: beforeRenderers,
                       beforeFootprint: beforeFootprint, baseHibernated: baseHibernated,
                       beat: beat, done: done)
            }
        }
    }

    private static func report(before: [BrowserWindowController.DebugHibernationTab],
                               beforeRenderers: [pid_t],
                               beforeFootprint: UInt64,
                               baseHibernated: Int,
                               beat: Heartbeat,
                               done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        let after = c.debugHibernationTabs
        let afterRenderers = rendererPIDs()
        let afterFootprint = helperFootprint()

        let drop = Int64(afterFootprint) - Int64(beforeFootprint)
        print(String(format: "[hib] 休眠後：renderer %d 個（%@）、helper 合計 %.1f MB（%+.1f MB）",
                     afterRenderers.count,
                     afterRenderers.map(String.init).joined(separator: ","),
                     Double(afterFootprint) / 1048576,
                     Double(drop) / 1048576))
        for tab in after {
            let snapshot = tab.state?.snapshotName == nil ? "冇" : "有"
            print("  [hib]   \(tab.surfaceKind) pid=\(tab.rendererPIDs) 快照=\(snapshot) \(tab.title.prefix(24))")
        }

        let dormant = after.filter { $0.surfaceKind != "cef" }
        check(dormant.count == 2, "預算：剛好兩個沒有引擎（現在 \(dormant.count) 個）")
        check(after.first(where: { $0.isActive })?.surfaceKind == "cef",
              "預算：前景那一個仍然是真引擎")

        // 用 pid 集合不相交而不是數量下降：CEF 會留一個 spare renderer。
        // 只看真的休眠了的分頁，前景那個當然仍然活著。
        let dormantIDs = Set(after.filter { $0.surfaceKind != "cef" }.map(\.id))
        let watched = before.filter { dormantIDs.contains($0.id) }.flatMap(\.rendererPIDs)
        let current = Set(afterRenderers)
        let stillAlive = watched.filter { current.contains($0) }
        check(!watched.isEmpty, "預算：休眠那兩個分頁有 pid 可以追（現在 \(watched.count) 個）")
        check(stillAlive.isEmpty,
              "預算：休眠那兩個分頁的 renderer 全部消失（仍然在：\(stillAlive)）")

        let countDrop = beforeRenderers.count - afterRenderers.count
        check(countDrop >= 2,
              "預算：renderer 數下降 ≥ 2（\(beforeRenderers.count) → \(afterRenderers.count)）")

        check(drop < -32 * 1024 * 1024,
              String(format: "預算：總 footprint 下降 > 32MB（實測 %.1f MB）", Double(-drop) / 1048576))

        // 同時看心跳次數：timer 沒有跑時 maxGap 會是 0。
        print(String(format: "[hib] 主執行緒心跳：%d 次、最大間隔 %.0fms",
                     beat.ticks, beat.maxGap * 1000))
        check(beat.ticks >= 10, "停頓：心肌 timer 真的跑了（\(beat.ticks) 次 ≥ 10）")
        check(beat.maxGap < 0.1,
              String(format: "停頓：單次休眠主執行緒最大停頓 < 100ms（實測 %.0fms）", beat.maxGap * 1000))

        let stats = c.debugHibernationStats
        check(stats.maxConcurrent == 1, "佇列：同時最多一個（現在 \(stats.maxConcurrent)）")
        check(stats.hibernated - baseHibernated == 2,
              "佇列：這一輪剛好休眠了兩個（現在 \(stats.hibernated - baseHibernated)）")
        check(stats.unresponsive == 0, "佇列：沒有 worker 不回應（現在 \(stats.unresponsive)）")

        if let last = c.debugHibernationLastResult {
            check(last.closeAcknowledged, "關閉：收到 OnBeforeClose")
            check(last.closeSeconds < 3,
                  String(format: "關閉：OnBeforeClose 在 3 秒內回來（實測 %.2fs）", last.closeSeconds))
        } else {
            check(false, "關閉：有休眠結果可以查")
        }

        check(c.debugInstalledViewCount == 1,
              "預算：休眠分頁的舊 view 已經拆掉（容器現在 \(c.debugInstalledViewCount) 個）")
        checkSnapshotsOnDisk(dormant)
        done()
    }

    /// 快照在磁碟上，而且小於 3MB。
    private static func checkSnapshotsOnDisk(_ dormant: [BrowserWindowController.DebugHibernationTab]) {
        guard let c = controller else { return }
        for tab in dormant {
            guard let name = tab.state?.snapshotName else {
                check(false, "快照：\(tab.title.prefix(16)) 有檔名（現在 nil）")
                continue
            }
            let url = c.snapshots.directory.appending(path: name)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
            check(size != nil && size! > 0,
                  "快照：\(tab.title.prefix(16)) 的 PNG 在磁碟上（\(size ?? -1) bytes）")
            check((size ?? .max) <= SnapshotStore.defaultMaxBytes,
                  "快照：\(tab.title.prefix(16)) 在 3MB 以內（\(size ?? -1) bytes）")
        }
    }

    // MARK: - 還原

    /// 還原：耗時（中位 300ms／最大 500ms）、捲動位置讀回、`canGoBack == false`、snapshot 先於引擎。
    /// 最後一條要在同一輪 runloop 驗：`debugActivate` 返回時引擎還未建立。
    private static func runWake(_ done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        c.debugUseStrictGuards()
        wakeSamples = []

        let tall = writeTallPage()
        let red = writePage("scope-hib-red.html", background: "rgb(255,0,0)", title: "Hib Red")

        c.debugCloseAllTabs()
        c.debugOpenTabs(urls: [tall])
        waitUntilLoaded(count: 1) {
            poll(timeout: 15, until: { c.debugTabs.first?.browserIdentifier != 0 }, then: { ok in
                check(ok, "準備：長頁的 browser 建立了")
                c.debugScroll(toY: 3000, at: 0) {
                    after(0.4) {
                        c.debugReadScrollY(at: 0) { value in
                            check(ScrollCapture.isRestored(target: 3000, actual: value),
                                  "準備：長頁捲到 3000（讀回 \(describeScroll(value))）")
                            openRedAndHibernate(c: c, red: red, done: done)
                        }
                    }
                }
            })
        }
    }

    private static func openRedAndHibernate(c: BrowserWindowController,
                                            red: URL,
                                            done: @escaping () -> Void) {
        // 長頁離開前台，截圖與捲動位置在那一刻記下。
        c.debugOpenTabs(urls: [red])
        waitUntilLoaded(count: 2) {
            c.debugAssumeUnansweredGuardsSafe()
            waitUntilDormant(1, timeout: 15) { ok in
                check(ok, "還原：長頁休眠了")
                let remembered = c.debugHibernatedScrollY(at: 0)
                check(ScrollCapture.isRestored(target: 3000, actual: remembered),
                      "還原：休眠時記住了捲動位置（現在 \(describeScroll(remembered))）")
                guard let tallID = c.debugTabs.first?.id else { return done() }
                wakeIteration(1, tallID: tallID, done: done)
            }
        }
    }

    private static func wakeIteration(_ n: Int, tallID: UUID, done: @escaping () -> Void) {
        guard let c = controller else { return done() }
        guard n <= wakeCycles else { return reportWake(done: done) }

        // 基準取在第一次還原之後：第一次會付出建引擎的一次過成本，那不是洩漏。
        if n == 2 {
            wakeFootprintBefore = ProcessSampler.ownFootprint().footprint
            wakeSubviewsBefore = c.debugContainerSubviewCount
        }

        // 不可以有別的還原在飛，否則 overlay 數會是 2。
        poll(timeout: 12, until: {
            c.debugPendingWakeCount == 0 && c.debugOverlayCount == 0 && c.debugDormantCount >= 1
        }, then: { ready in
            if !ready {
                check(false, "還原 #\(n)：開始之前沒有其他還原在飛（pending \(c.debugPendingWakeCount)、overlay \(c.debugOverlayCount)）")
            }

            c.debugActivate(index: 0)

            // 必須在同一輪 runloop 驗，引擎還未建。
            check(c.debugOverlayCount == 1,
                  "還原 #\(n)：snapshot 那一層在切換的同一輪 runloop 已掛上（現在 \(c.debugOverlayCount)）")
            let pending = c.debugPendingWakeTrace(tallID)
            check(pending?.eventNames == ["snapshotShown"],
                  "還原 #\(n)：那一刻只有「見到 snapshot」，引擎還未建（現在 \(String(describing: pending?.eventNames))）")
            check(pending?.entries.first?.note == "snapshot",
                  "還原 #\(n)：那一層是 **有圖** 的 snapshot（現在 \(String(describing: pending?.entries.first?.note))）")

            // 記住開始前的累計次數：上一輪的 terminal trace 仍然是 `wakeTraces.last`，會假性通過。
            let tracesBefore = c.debugWakeTraceTotal
            poll(timeout: 10, until: {
                c.debugWakeTraceTotal > tracesBefore
                    && c.debugLastWakeTrace?.tabID == tallID
                    && c.debugPendingWakeCount == 0
                    && c.debugOverlayCount == 0
            }, then: { finished in
                check(finished, "還原 #\(n)：完成了（新的 trace \(c.debugWakeTraceTotal - tracesBefore) 條）")
                check(c.debugOverlayCount == 0,
                      "還原 #\(n)：完成之後 snapshot 那一層收起了（現在 \(c.debugOverlayCount)）")
                guard let trace = c.debugLastWakeTrace else { return done() }

                check(trace.orderingProblems.isEmpty,
                      "還原 #\(n)：次序正確（\(trace.eventNames.joined(separator: ">"))）")
                check((trace.snapshotLead ?? 1) > 0,
                      String(format: "還原 #%d：snapshot 比引擎早 %.0fms", n,
                             (trace.snapshotLead ?? 0) * 1000))
                if let ms = trace.millisecondsToInteractive {
                    wakeSamples.append(ms)
                } else {
                    check(false, "還原 #\(n)：有「可互動」的時間（現在 nil）")
                }

                c.debugReadScrollY(at: 0) { value in
                    check(ScrollCapture.isRestored(target: 3000, actual: value),
                          "還原 #\(n)：捲動回到 3000（讀回 \(describeScroll(value))）")
                    check(trace.scrollRestored,
                          "還原 #\(n)：時序裡也記住了讀回的值（\(describeScroll(trace.scrollActual))）")
                    check(c.debugCanGoBack(at: 0) == false,
                          "還原 #\(n)：沒有上一頁 —— D9 的結構性事實")
                    // 切回紅頁，令長頁再休眠一次。
                    c.debugActivate(index: 1)
                    poll(timeout: 12, until: { c.debugDormantCount >= 1 }, then: { _ in
                        let own = ProcessSampler.ownFootprint().footprint
                        NSLog("[scope] 還原 #%d 之後：主進程 %.1fMB（較開始 %+.1fMB、每個 view %d）",
                              n, Double(own) / 1_048_576,
                              (Double(own) - Double(wakeFootprintBefore)) / 1_048_576,
                              c.debugContainerSubviewCount)
                        wakeIteration(n + 1, tallID: tallID, done: done)
                    })
                }
            })
        })
    }

    private static func reportWake(done: @escaping () -> Void) {
        let samples = wakeSamples.sorted()
        check(samples.count == wakeCycles, "還原：\(wakeCycles) 次樣本（現在 \(samples.count)）")

        // 還原之後主進程與容器有沒有留下東西。門檻 4MB／次：一張解碼後的 snapshot 是 14MB。
        if let c = controller {
            let now = ProcessSampler.ownFootprint().footprint
            let delta = Int64(now) - Int64(wakeFootprintBefore)
            let measured = max(1, wakeCycles - 1)
            let perWake = Double(delta) / Double(measured) / 1_048_576
            print(String(format: "[hib] 還原 %d 次（量第 2 至第 %d 次）：主進程 %+.1fMB"
                         + "（每次 %+.2fMB）、容器 view %d → %d",
                         wakeCycles, wakeCycles, Double(delta) / 1_048_576, perWake,
                         wakeSubviewsBefore, c.debugContainerSubviewCount))
            check(delta < 40 * 1_048_576,
                  String(format: "還原：第 2 至第 \(wakeCycles) 次之間主進程增加 < 40MB（實測 %+.1fMB）",
                         Double(delta) / 1_048_576))
            check(c.debugContainerSubviewCount <= wakeSubviewsBefore,
                  "還原：容器沒有累積孤兒 view（\(wakeSubviewsBefore) → \(c.debugContainerSubviewCount)）")
        }

        guard let first = samples.first, let last = samples.last, samples.count >= 5 else {
            return done()
        }
        let median = samples[samples.count / 2]
        print(String(format: "[hib] 還原延遲：最小 %.0fms、中位數 %.0fms、最大 %.0fms（%d 次）",
                     first, median, last, samples.count))
        check(median < 300,
              String(format: "還原：中位數 < 300ms（實測 %.0fms）", median))
        check(last < 500,
              String(format: "還原：最大 < 500ms（實測 %.0fms）", last))
        done()
    }

    private static func describeScroll(_ value: Double?) -> String {
        guard let value else { return "nil（不知道）" }
        return String(format: "%.2f", value)
    }

    /// 夠長的本地頁，捲動前後的畫面不同。
    private static func writeTallPage() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scope-hib-tall.html")
        var sections = ""
        for index in 0..<8 {
            sections += "<div class=\"box\" data-i=\"\(index)\"></div>"
        }
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>Hib Tall</title>
        <style>
          html,body{margin:0;background:rgb(0,128,0);color:#fff;font:16px -apple-system}
          .box{height:1000px;border-bottom:1px solid rgba(255,255,255,.25)}
          #marker{position:absolute;top:3000px;left:0;right:0;height:60px;background:rgb(255,255,0)}
        </style>
        <body>\(sections)<div id="marker"></div></body>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - 等待

    static func waitUntilLoaded(count: Int, timeout: TimeInterval = 25,
                                        _ next: @escaping () -> Void) {
        guard let c = controller else { return next() }
        poll(timeout: timeout) {
            c.debugTabs.count == count && c.debugTabs.allSatisfy { !$0.isLoading }
        } then: { ok in
            check(ok, "準備：\(count) 個分頁載入完成（現在 \(c.debugTabs.count) 個，載入中 \(c.debugTabs.filter(\.isLoading).count) 個）")
            next()
        }
    }

    static func waitUntilDormant(_ target: Int, timeout: TimeInterval,
                                         _ next: @escaping (Bool) -> Void) {
        guard let c = controller else { return next(false) }
        poll(timeout: timeout, until: { c.debugDormantCount >= target }, then: next)
    }

    // MARK: - 量度工具

    private static func rendererPIDs() -> [pid_t] {
        ProcessSampler.renderers().map { $0.pid }
    }

    /// 全部 helper 的 `phys_footprint` 合計（與 `scripts/pid-mem.swift` 同一把尺），不含主進程。
    private static func helperFootprint() -> UInt64 {
        ProcessSampler.totalFootprint(ProcessSampler.bundleProcesses())
    }

    private static func budgetURLs() -> [URL] {
        if let raw = ProcessInfo.processInfo.environment["SCOPE_HIB_URLS"], !raw.isEmpty {
            return raw.split(separator: ",").compactMap {
                URL(string: String($0).trimmingCharacters(in: .whitespaces))
            }
        }
        // 後備的 file:// 頁同源，會共用 renderer，所以「下降 ≥ 2」會紅。
        return [
            writePage("scope-hib-budget-a.html", background: "rgb(240,240,240)", title: "A"),
            writePage("scope-hib-budget-b.html", background: "rgb(230,230,250)", title: "B"),
            writePage("scope-hib-budget-c.html", background: "rgb(250,230,230)", title: "C")
        ]
    }

    private static func describe(_ pixel: (r: Int, g: Int, b: Int)?) -> String {
        guard let pixel else { return "nil" }
        return "rgb(\(pixel.r), \(pixel.g), \(pixel.b))"
    }

    private static func matches(_ pixel: (r: Int, g: Int, b: Int)?, _ expect: (Int, Int, Int)) -> Bool {
        guard let pixel else { return false }
        return abs(pixel.r - expect.0) <= 12
            && abs(pixel.g - expect.1) <= 12
            && abs(pixel.b - expect.2) <= 12
    }

    // MARK: - 小工具

    static func writePage(_ name: String, background: String, title: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>\(title)</title>
        <style>html,body{margin:0;height:100%;background:\(background)}</style>
        <body></body>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func check(_ ok: Bool, _ message: String) {
        assertions += 1
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    static func finish() {
        // 回歸會獨立重數 `PASS` 行，與這裡的數目對帳。
        if failures == 0 {
            print("結果：PASS（\(assertions) 條）")
        } else {
            print("結果：FAIL（\(assertions) 條，\(failures) 條紅）")
        }
        if ProcessInfo.processInfo.environment["SCOPE_HIB_QUIT"] != nil {
            exit(failures == 0 ? 0 : 1)
        }
    }

    static func after(_ seconds: TimeInterval, _ body: @escaping () -> Void) {
        final class Box: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let box = Box(body)
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { box.body() }
        }
    }

    static func poll(timeout: TimeInterval,
                             until condition: @escaping () -> Bool,
                             then done: @escaping (Bool) -> Void) {
        final class Box: @unchecked Sendable {
            let condition: () -> Bool
            let done: (Bool) -> Void
            let deadline: Date
            var timer: Timer?
            init(timeout: TimeInterval, condition: @escaping () -> Bool, done: @escaping (Bool) -> Void) {
                self.condition = condition
                self.done = done
                self.deadline = Date().addingTimeInterval(timeout)
            }
        }
        let box = Box(timeout: timeout, condition: condition, done: done)
        box.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                if box.condition() {
                    box.timer?.invalidate()
                    box.timer = nil
                    box.done(true)
                } else if Date() > box.deadline {
                    box.timer?.invalidate()
                    box.timer = nil
                    box.done(false)
                }
            }
        }
    }
}
