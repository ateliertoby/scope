import AppKit
import Foundation
import ImageIO

import Browser
import CEFContent
import Content

/// M3 C8：G5 的量測台（十個真實網站，九個休眠）。
///
/// 為甚麼要專門一節，而不是「開十個站、看 Activity Monitor」：
///
/// | 要證明的事 | 肉眼／單次讀數會怎樣騙人 |
/// |---|---|
/// | 9 個休眠分頁的額外記憶體 < 30MB | 「總記憶體由 1.3GB 跌到 400MB」只證明**省了**，不證明**額外成本小** |
/// | 沒有偷偷把 snapshot 解碼留在記憶體 | 九張 2360×1520 的圖是 126MB，而它與「快取」在同一個數字裡 |
/// | 前台那個分頁仍然是引擎 | 休眠到前台分頁會令量測變成「0 個 active」的量測 |
///
/// 所以這一節做三件事：
///
/// 1. **三個相位。** A＝只有 1 個分頁（未去過其餘九個）；B＝1 active ＋ 9
///    休眠；C＝把那九個關掉之後。判定用 `B − C`（同樣的快取、只差有沒有
///    那九個休眠分頁），`B − A` 只用來展示「去過九個站本身要幾多記憶體」。
///    理由與第一次演練的數字寫在 `G5Budget` 的檔頭。
/// 2. **前提先驗。** 9 個真的休眠了、前台真的是引擎、分頁數真的是 10 ——
///    任何一項不成立就報「前提失敗」，而不是讓一條 0 個休眠分頁的斷言
///    空真通過（C6 的第 5 條發現）。
/// 3. **兩條獨立證據。** renderer 數（引擎真的走了沒有）與
///    `debugHibernatedStates`（快照檔名、網址、捲動位置）。
///
/// 用法：
/// ```
/// SCOPE_HIB_DIR=/tmp/scope-g5/snap SCOPE_G5_SETTLE=600 SCOPE_G5_QUIT=1 \
/// SCOPE_HIB_OFF=0 SCOPE_HIB_AFTER=100 SCOPE_HIB_SCAN=5 SCOPE_SESSION_OFF=1 \
///   ./build/Scope.app/Contents/MacOS/Scope
/// ```
/// `SCOPE_G5_SETTLE` 是每個相位靜置幾秒（預設 600＝10 分鐘，與計劃 §8.3
/// 寫死的協定一致）。**寧願慢，也不要兩個相位的快取年齡不同**。
@MainActor
enum G5Diagnostics {

    // MARK: - 設定

    /// 與 soak 同一份十站清單。**一定要同一份**：G5 的數字要能與 soak 的
    /// 記憶體曲線對得上，否則「1.3GB 的 10 個站」是哪 10 個站都講不清。
    private static var sites: [String] { SoakDiagnostics.sites }

    private static var controller: BrowserWindowController?
    private static var failures = 0
    private static var assertions = 0

    private static var settleSeconds: Double = 600
    private static var sampleGap: Double = 5
    private static var samplesToTake = 5

    /// 相位 A／B／C 的 footprint 序列（每個相位每 30 秒一格）。
    private static var seriesA: [UInt64] = []
    private static var seriesB: [UInt64] = []
    private static var seriesC: [UInt64] = []

    private static var renderersA = 0
    private static var renderersB = 0
    private static var renderersC = 0

    /// 相位 B 那一刻的現場（判定要用，但到收尾時已經變了）。
    private static var bHibernated = 0
    private static var bTabCount = 0
    private static var bActiveIsEngine = false
    private static var bSnapshotBytes: UInt64 = 0
    private static var bDecodedIfHeld: UInt64 = 0

    // MARK: - 入口

    static func scheduleIfRequested() {
        guard ProcessInfo.processInfo.environment["SCOPE_G5_TEST"] != nil else { return }
        let environment = ProcessInfo.processInfo.environment
        settleSeconds = environment["SCOPE_G5_SETTLE"].flatMap(Double.init) ?? 600
        sampleGap = environment["SCOPE_G5_GAP"].flatMap(Double.init) ?? 5
        samplesToTake = environment["SCOPE_G5_SAMPLES"].flatMap(Int.init) ?? 5

        if environment["SCOPE_HIB_DIR"] == nil {
            NSLog("[scope] G5：注意，沒有設 SCOPE_HIB_DIR，快照會寫進預設目錄")
        }
        // **不可以只判斷 `!= nil`。** `soak.sh` 與這一節的腳本都會明寫
        // `SCOPE_HIB_OFF=0`（＝開著），而協調器對「有這個變數」與「值是 0」
        // 的處理不同（0 ＝ 開）。第一版寫 `!= nil`，於是每一次正確的設定
        // 都會印一句「這個量測需要休眠開著」的假警報 —— 一句永遠亮著的
        // 警告等於沒有警告。
        if let off = environment["SCOPE_HIB_OFF"], !off.isEmpty, off != "0" {
            NSLog("[scope] G5：SCOPE_HIB_OFF=%@ —— 這個量測需要休眠開著", off)
        }
        print("== M3 C8：G5（10 個真實網站，9 個休眠）==")
        print(String(format: "   靜置 %.0fs／相位，取樣 %d 次 × %.0fs",
                     settleSeconds, samplesToTake, sampleGap))
        waitForWindow(attempt: 0)
    }

    private static func waitForWindow(attempt: Int) {
        guard attempt < 150 else {
            print("[g5] 等不到可用的視窗")
            exit(2)
        }
        after(0.2) {
            MainActor.assumeIsolated {
                guard let candidate = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first,
                    let window = candidate.window,
                    window.isVisible,
                    let surface = candidate.debugActiveCEFSurface,
                    surface.isBrowserCreated
                else {
                    waitForWindow(attempt: attempt + 1)
                    return
                }
                controller = candidate
                phaseA()
            }
        }
    }

    // MARK: - 相位 A：只有 1 個分頁

    private static func phaseA() {
        guard let controller else { return }
        check(controller.tabCount == 1,
              "相位 A：一開始只有 1 個分頁（現在 \(controller.tabCount)）")
        if controller.tabCount > 1 {
            print("[g5] 有 \(controller.tabCount) 個分頁 —— 這個量測要由「只有 1 個」開始")
            finish(code: 2)
            return
        }
        guard let url = URL(string: sites[0]) else { finish(code: 2); return }
        controller.debugActiveSurface?.load(url)

        waitAllLoaded(timeout: 150) { ok in
            check(ok, "相位 A：第一個網站載入完成")
            print(String(format: "[g5] 相位 A：靜置 %.0fs", settleSeconds))
            settle("A 只有 1 個分頁", seconds: settleSeconds) { series, renderers in
                seriesA = series
                renderersA = renderers
                check(!series.isEmpty, "相位 A：量到 footprint（\(series.count) 格）")
                print("[g5] 相位 A：\(format(median(series)))／renderer \(renderers)")
                logBreakdown("A")
                phaseB()
            }
        }
    }

    // MARK: - 相位 B：1 active ＋ 9 hibernated

    private static func phaseB() {
        guard let controller else { return }
        let urls = sites.dropFirst().compactMap { URL(string: $0) }
        controller.debugOpenTabs(urls: urls)
        // 開完九個之後前台是第 10 個。要回到第 1 個，否則它永遠不會休眠
        // （政策第一條），而「9 個休眠」就永遠等不到。
        controller.debugActivate(index: 0)

        check(controller.tabCount == sites.count,
              "相位 B：開了 \(sites.count) 個分頁（現在 \(controller.tabCount)）")

        // **逐個看一秒半。** `openNewTab` 會選中新分頁，但下一個分頁在幾
        // 毫秒之後就把它換走 —— 那一刻頁面還未畫過，`FrameCache` 截到的
        // 是空白（實測：九個休眠分頁全部「snapshot 冇」，變成文字卡片）。
        // 文字卡片比快照卡片**更省**記憶體，用它去過 G5 等於量了一個
        // 使用者不會見到的狀態。所以每個分頁真的要上前台一次。
        visitEachTab(step: 1) {
            waitAllLoaded(timeout: 180) { ok in
                check(ok, "相位 B：九個網站全部載入完成")
                waitAllHibernated()
            }
        }
    }

    /// 逐個分頁上前台 1.5 秒（令它真的畫過、離開時截得到圖），最後回到第 1 個。
    private static func visitEachTab(step: Int, completion: @escaping () -> Void) {
        guard let controller else { completion(); return }
        if step >= sites.count {
            controller.debugActivate(index: 0)
            after(1.5) { completion() }
            return
        }
        controller.debugActivate(index: step)
        after(1.5) {
            visitEachTab(step: step + 1, completion: completion)
        }
    }

    private static func waitAllHibernated(deadline: Date? = nil) {
        guard let controller else { return }
        let expected = sites.count - 1
        // 等休眠的上限。預設 600 秒（十個站、掃描 30 秒、一次一個 —— 最壞
        // 情況要幾分鐘）；`SCOPE_G5_HIB_TIMEOUT` 可以縮短，用來示範
        // 「等不到休眠」時報的是**前提失敗**而不是一條空真的 PASS。
        //
        // **截止時間要在第一次呼叫時算好，然後一路傳下去。** 第一版把它
        // 算在函式裡面，而這個函式每 2 秒自我重入一次 —— 於是每一次重入
        // 都得到「現在 + timeout」，deadline 永遠不會到。症狀不是報錯，
        // 是**永遠等下去**：破壞實驗（`SCOPE_HIB_OFF=1`）跑了 10 分鐘
        // 都沒有印出「等不到 9 個休眠」。
        let limit = ProcessInfo.processInfo.environment["SCOPE_G5_HIB_TIMEOUT"]
            .flatMap(Double.init) ?? 600
        let deadline = deadline ?? Date().addingTimeInterval(limit)
        let stats = controller.debugHibernationStats

        if controller.debugHibernatedCount < expected {
            guard Date() < deadline else {
                check(false, "相位 B：等不到 \(expected) 個休眠（現在 \(controller.debugHibernatedCount)，"
                      + "掃描 \(stats.scans) 次、休眠 \(stats.hibernated) 次、失敗 \(stats.failed) 次）")
                finish(code: 2)
                return
            }
            after(2) { waitAllHibernated(deadline: deadline) }
            return
        }

        let after = controller.debugHibernationStats
        check(controller.debugHibernatedCount == expected,
              "相位 B：\(expected) 個分頁休眠了（現在 \(controller.debugHibernatedCount)）")
        check(after.hibernated == expected,
              "相位 B：休眠次數 \(after.hibernated)（期望 \(expected)）")
        check(after.failed == 0, "相位 B：休眠失敗 0 次（現在 \(after.failed)）")
        check(after.maxConcurrent == 1,
              "相位 B：同時最多 1 個（現在 \(after.maxConcurrent)）")

        // 前台那個仍然是引擎 —— 這是「9 個休眠」這個前提的另一半。
        let activeIsEngine = controller.debugActiveCEFSurface?.isBrowserCreated == true
        check(activeIsEngine, "相位 B：前台分頁仍然是引擎")

        bHibernated = controller.debugHibernatedCount
        bTabCount = controller.tabCount
        bActiveIsEngine = activeIsEngine
        measureSnapshots(controller)

        print(String(format: "[g5] 相位 B：靜置 %.0fs", settleSeconds))
        settle("B 1 active + \(expected) 休眠", seconds: settleSeconds) { series, renderers in
            seriesB = series
            renderersB = renderers
            print("[g5] 相位 B：\(format(median(series)))／renderer \(renderers)")
            // 9 個分頁休眠之後，renderer 不應該是「每個分頁一個」。這條
            // 是「引擎真的走了」的獨立證據（政策算對不對，與此無關）。
            check(renderers < sites.count,
                  "相位 B：renderer \(renderers) 個 < \(sites.count)（九個休眠分頁沒有各自一個）")
            logBreakdown("B")
            phaseC()
        }
    }

    /// 九張快照的磁碟大小與「如果全部解碼」的體積。
    ///
    /// 讀像素尺寸而**不解碼**（`CGImageSourceCopyPropertiesAtIndex`）——
    /// 這一節本身不可以成為「多解碼九張圖」的原因。
    private static func measureSnapshots(_ controller: BrowserWindowController) {
        let directory = controller.debugSnapshotDirectory
        var disk: UInt64 = 0
        var decoded: UInt64 = 0
        var missing = 0
        for state in controller.debugHibernatedStates {
            guard let name = state.snapshot else { missing += 1; continue }
            let url = directory.appendingPathComponent(name)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
               let bytes = attributes[.size] as? NSNumber {
                disk += bytes.uint64Value
            }
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int {
                decoded += UInt64(width * height * 4)
            }
        }
        bSnapshotBytes = disk
        bDecodedIfHeld = decoded
        check(missing == 0, "相位 B：每個休眠分頁都有快照（冇圖 \(missing) 個）")
        print("[g5] 快照：磁碟 \(format(disk))，若全部解碼 \(format(decoded))")
    }

    // MARK: - 相位 C：關掉那 9 個，再量一次

    private static func phaseC() {
        guard let controller else { return }
        let dormant = controller.debugTabs.filter(\.isDormant).map(\.index).sorted(by: >)
        check(dormant.count == sites.count - 1,
              "相位 C：關之前有 \(sites.count - 1) 個休眠分頁（現在 \(dormant.count)）")
        for index in dormant {
            controller.debugCloseTab(index: index)
        }
        check(controller.tabCount == 1,
              "相位 C：只剩 1 個分頁（現在 \(controller.tabCount)）")

        print(String(format: "[g5] 相位 C：靜置 %.0fs", settleSeconds))
        settle("C 只有 1 個分頁（最晚）", seconds: settleSeconds) { series, renderers in
            seriesC = series
            renderersC = renderers
            print("[g5] 相位 C：\(format(median(series)))／renderer \(renderers)")
            logBreakdown("C")
            report()
        }
    }

    // MARK: - 判定

    private static func report() {
        let fresh = median(seriesA)
        let withHib = median(seriesB)
        let closed = median(seriesC)
        // C 相位之內的漂移：第一個樣本與最後一個的差。靜置 10 分鐘之後
        // 它應該接近 0；如果它還在升，那條「B − C 略為低估」就要算進判定。
        let drift = seriesC.count > 1 ? Int64(seriesC[seriesC.count - 1]) - Int64(seriesC[0]) : 0

        print("")
        print("== G5 量測 ==")
        print("  相位 A（只有 1 個分頁，未去過其餘九個）：\(format(fresh))，renderer \(renderersA)")
        print("  相位 B（1 active + \(bHibernated) 休眠）：\(format(withHib))，renderer \(renderersB)")
        print("  相位 C（關掉那九個之後）：\(format(closed))，renderer \(renderersC)")
        print("  C 相位內漂移：\(formatSigned(drift))（\(seriesC.count) 格）")
        print("  快照磁碟 \(format(bSnapshotBytes))；若九張全部解碼 \(format(bDecodedIfHeld))")

        let measurement = G5Budget.Measurement(
            freshSingleTab: fresh,
            hibernated: withHib,
            closedSingleTab: closed,
            driftBytes: drift,
            hibernatedTabs: bHibernated,
            expectedHibernatedTabs: sites.count - 1,
            activeIsEngine: bActiveIsEngine,
            tabCount: bTabCount,
            expectedTabCount: sites.count,
            decodedBytesIfHeld: bDecodedIfHeld)

        let verdict = G5Budget.judge(measurement)
        let summary = G5Budget.summary(measurement, verdict: verdict)
        print("  B−C（判定用的那一條）：\(formatSigned(measurement.extra))")
        print("  B−A（去過九個站本身的成本，與休眠無關）：\(formatSigned(measurement.visitCost))")
        if let fraction = measurement.decodedFraction {
            print(String(format: "  額外記憶體 = 全部解碼的 %.1f%%（沒有留 bitmap 的話會遠低於 100%%）",
                         fraction * 100))
        }
        print("  判定：\(summary)")
        print("")

        switch verdict {
        case .pass:
            check(true, "G5：\(summary)")
            // D10：如果九張圖都解碼留在記憶體，額外記憶體會 ≥ 全部解碼。
            // 量到的份額遠低於一半，就證明「只存路徑」那條設計真的生效了。
            if let fraction = measurement.decodedFraction {
                check(fraction < 0.5,
                      String(format: "D10：額外記憶體只有全部解碼的 %.1f%%（< 50%%）", fraction * 100))
            } else {
                check(false, "D10：讀不到快照的像素尺寸，無法驗「沒有留 bitmap」")
            }
        case .premiseFailed, .inconclusive, .belowTarget, .fail:
            check(false, "G5：\(summary)")
        }

        logBreakdown("收尾")
        finish(code: {
            switch verdict {
            case .pass: return 0
            case .premiseFailed: return 4
            case .inconclusive: return 3
            case .belowTarget: return 2
            case .fail: return 1
            }
        }())
    }

    // MARK: - 靜置與取樣

    /// 靜置，期間每 30 秒記一格 footprint。
    ///
    /// 為甚麼要序列而不是「等 10 分鐘之後讀一次」：一次讀數分不出「穩定」
    /// 與「正在上升」。序列會在報告裡留成一條線，而「這 10 分鐘內它還在
    /// 升」是判斷「這個相位站不站得住」的唯一證據。
    private static func settle(_ label: String,
                               seconds: Double,
                               completion: @escaping ([UInt64], Int) -> Void) {
        let started = Date()
        var series: [UInt64] = []
        var lastRenderers = 0

        func tick() {
            let elapsed = Date().timeIntervalSince(started)
            let sample = footprint()
            series.append(sample.total)
            lastRenderers = sample.renderers
            if elapsed >= seconds {
                // 靜置完之後再連取幾格：單一格會被一次 GC／一次快取抖動決定。
                sampleBurst(label: label, tick: 0) { burst in
                    completion(series + burst, lastRenderers)
                }
                return
            }
            after(30) { tick() }
        }
        tick()
    }

    private static func sampleBurst(label: String, tick index: Int,
                                    completion: @escaping ([UInt64]) -> Void) {
        guard index < samplesToTake else { completion([]); return }
        after(sampleGap) {
            let sample = footprint()
            NSLog("[scope] G5 %@ 取樣 %d/%d：%@", label, index + 1, samplesToTake,
                  format(sample.total))
            sampleBurst(label: label, tick: index + 1) { rest in
                completion([sample.total] + rest)
            }
        }
    }

    private static func footprint() -> (total: UInt64, renderers: Int) {
        let processes = ProcessSampler.bundleProcesses()
        let own = ProcessSampler.ownFootprint()
        return (ProcessSampler.totalFootprint(processes) + own.footprint,
                processes.filter { $0.path.contains("Helper (Renderer)") }.count)
    }

    /// 印出「誰用掉了記憶體」。沒有這一行，`+163MB` 只能靠猜 —— 而猜錯
    /// 的方向是把「網絡快取」當成「休眠分頁」。
    private static func logBreakdown(_ label: String) {
        let processes = ProcessSampler.bundleProcesses()
        let own = ProcessSampler.ownFootprint()

        func sum(_ match: (String) -> Bool) -> (count: Int, bytes: UInt64) {
            var count = 0
            var bytes: UInt64 = 0
            for process in processes where match(process.path) {
                count += 1
                bytes += process.footprintBytes
            }
            return (count, bytes)
        }

        let renderer = sum { $0.contains("Helper (Renderer)") }
        let network = sum { $0.contains("Helper (Network)") }
        let gpu = sum { $0.contains("Helper (GPU)") }
        let storage = sum { $0.contains("Helper (Storage)") }
        let other = sum { path in
            !path.contains("Helper (Renderer)") && !path.contains("Helper (Network)")
                && !path.contains("Helper (GPU)") && !path.contains("Helper (Storage)")
        }
        // 「其他」要講出名字。第一次演練看到「其他 3×93.7MB」，我第一反應是
        // 「renderer 之外還有什麼」—— 沒有名字就只能猜，而猜錯的方向正是
        // 把網絡服務的快取當成休眠分頁的成本。CEF 的 network service 在這
        // 個 build 裡叫 `Scope Helper`（沒有 `(Network)` 後綴）。
        var otherNames: [String: (count: Int, bytes: UInt64)] = [:]
        for process in processes where !process.path.contains("Helper (Renderer)")
            && !process.path.contains("Helper (Network)")
            && !process.path.contains("Helper (GPU)")
            && !process.path.contains("Helper (Storage)") {
            let name = (process.path as NSString).lastPathComponent
            var entry = otherNames[name] ?? (0, 0)
            entry.count += 1
            entry.bytes += process.footprintBytes
            otherNames[name] = entry
        }
        let otherDetail = otherNames
            .sorted { $0.value.bytes > $1.value.bytes }
            .map { "\($0.key)×\($0.value.count) \(format($0.value.bytes))" }
            .joined(separator: "、")
        print("[g5] \(label) 分工：主進程 \(format(own.footprint))"
              + "／renderer \(renderer.count)×\(format(renderer.bytes))"
              + "／network \(network.count)×\(format(network.bytes))"
              + "／GPU \(gpu.count)×\(format(gpu.bytes))"
              + "／storage \(storage.count)×\(format(storage.bytes))"
              + "／其他 \(other.count)×\(format(other.bytes))"
              + (otherDetail.isEmpty ? "" : "（\(otherDetail)）"))
    }

    // MARK: - 等頁面

    /// 等全部**有引擎**的分頁 `readyState` 到 complete／interactive。
    ///
    /// 已休眠的分頁跳過（它沒有引擎可以問）。這在相位 B 的載入階段不會
    /// 發生（載入中的分頁被 `loading` 守衛擋住），但程式不應該靠那個巧合。
    private static func waitAllLoaded(timeout: Double, completion: @escaping (Bool) -> Void) {
        guard let controller else { completion(false); return }
        let deadline = Date().addingTimeInterval(timeout)

        func attempt() {
            guard Date() < deadline else { completion(false); return }
            if controller.debugTabs.contains(where: \.isLoading) {
                after(2) { attempt() }
                return
            }
            probeReadyStates { states in
                let ready = !states.isEmpty
                    && states.allSatisfy { $0.contains("complete") || $0.contains("interactive") }
                if !ready {
                    after(2) { attempt() }
                    return
                }
                completion(true)
            }
        }
        attempt()
    }

    private static func probeReadyStates(_ completion: @escaping ([String]) -> Void) {
        guard let controller else { completion([]); return }
        let surfaces = controller.debugCEFSurfaces
        guard !surfaces.isEmpty else { completion([]); return }
        var results = [String](repeating: "", count: surfaces.count)

        func step(_ index: Int) {
            guard index < surfaces.count else { completion(results); return }
            surfaces[index].debugProbe("document.readyState") { value in
                results[index] = value
                step(index + 1)
            }
        }
        step(0)
    }

    // MARK: - 小工具

    private static func median(_ values: [UInt64]) -> UInt64 {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func format(_ bytes: UInt64) -> String {
        String(format: "%.1fMB", Double(bytes) / 1_048_576)
    }

    private static func formatSigned(_ bytes: Int64) -> String {
        String(format: "%+.1fMB", Double(bytes) / 1_048_576)
    }

    private static func check(_ ok: Bool, _ message: String) {
        assertions += 1
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    private static func finish(code: Int32) {
        if failures == 0 {
            print("結果：PASS（\(assertions) 條）")
        } else {
            print("結果：FAIL（\(assertions) 條，\(failures) 條紅）")
        }
        if ProcessInfo.processInfo.environment["SCOPE_G5_QUIT"] != nil {
            exit(failures == 0 ? code : max(code, 1))
        }
    }

    private static func after(_ seconds: TimeInterval, _ body: @escaping () -> Void) {
        final class Box: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let box = Box(body)
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { box.body() }
        }
    }
}
