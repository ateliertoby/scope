import AppKit
import Foundation
import ImageIO

import Browser
import CEFContent
import Content

/// 十個真實網站、九個休眠的記憶體量測。
/// 相位：A＝1 個分頁；B＝1 active ＋ 9 休眠；C＝關掉那九個。判定用 `B − C`，`B − A` 只供參考。
/// 前提（休眠數、前台引擎、分頁數）不成立就報「前提失敗」，不可以空真通過。
/// 用法見 `scripts/g5-test.sh`；`SCOPE_G5_SETTLE` 是每個相位的靜置秒數（預設 600），三個相位必須一致。
@MainActor
enum G5Diagnostics {

    // MARK: - 設定

    /// 一定要與 soak 用同一份清單，兩邊的記憶體數字才可以對照。
    private static var sites: [String] { SoakDiagnostics.sites }

    private static var controller: BrowserWindowController?
    private static var failures = 0
    private static var assertions = 0

    private static var settleSeconds: Double = 600
    private static var sampleGap: Double = 5
    private static var samplesToTake = 5

    /// 每個相位的 footprint 序列，每 30 秒一格。
    private static var seriesA: [UInt64] = []
    private static var seriesB: [UInt64] = []
    private static var seriesC: [UInt64] = []

    private static var renderersA = 0
    private static var renderersB = 0
    private static var renderersC = 0

    /// 相位 B 的現場，收尾判定時已經變了，所以要先記下。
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
        // `SCOPE_HIB_OFF=0` 代表開著，不可以只判斷 `!= nil`。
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
        // 前台必須回到第 1 個分頁，否則它永遠不會休眠，湊不夠 9 個。
        controller.debugActivate(index: 0)

        check(controller.tabCount == sites.count,
              "相位 B：開了 \(sites.count) 個分頁（現在 \(controller.tabCount)）")

        // 每個分頁都要真的上前台畫過，否則截到空白而變成文字卡片，
        // 那比快照卡片更省記憶體，會令量測偏低。
        visitEachTab(step: 1) {
            waitAllLoaded(timeout: 180) { ok in
                check(ok, "相位 B：九個網站全部載入完成")
                waitAllHibernated()
            }
        }
    }

    /// 逐個分頁上前台 1.5 秒，最後回到第 1 個。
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
        // `SCOPE_G5_HIB_TIMEOUT` 可以縮短等待上限。
        // 截止時間只可以在第一次呼叫時算：這個函式會自我重入，重算就永遠不會到期。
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
            // renderer 數是「引擎真的走了」的獨立證據。
            check(renderers < sites.count,
                  "相位 B：renderer \(renderers) 個 < \(sites.count)（九個休眠分頁沒有各自一個）")
            logBreakdown("B")
            phaseC()
        }
    }

    /// 快照的磁碟大小與全部解碼後的體積。只讀像素尺寸，不解碼，免得影響量測。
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
        // C 相位內的漂移，應該接近 0；仍在上升代表 `B − C` 偏低。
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
            // 解碼份額遠低於一半，證明只存路徑、沒有把圖留在記憶體。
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

    /// 靜置，期間每 30 秒記一格 footprint：單次讀數分不出「穩定」與「正在上升」。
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
                // 連取幾格，避免單一格被 GC 或快取抖動決定。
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

    /// 印出記憶體的組成，免得把網絡快取當成休眠分頁的成本。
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
        // 「其他」要列名字：CEF 的 network service 叫 `Scope Helper`，沒有 `(Network)` 後綴。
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

    /// 等全部有引擎的分頁 `readyState` 到 complete／interactive；已休眠的跳過。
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
