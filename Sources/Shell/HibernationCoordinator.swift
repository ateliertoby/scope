import Browser
import Content
import Foundation

/// 一次休眠動作的結果。
///
/// `problem == nil` 才算「成功休眠」。`closeAcknowledged == false` **不算失敗**：
/// CEF 偶爾不會回報 `OnBeforeClose`（或者回報得比 3 秒更慢），而那時 browser
/// 其實已經放手了。把它當失敗會令佇列停下來或者重試 —— 兩種都比「照樣當成功、
/// 留一行 log」差。
struct HibernationResult: Equatable {
    let id: UUID
    let snapshotName: String?
    let closeAcknowledged: Bool
    let closeSeconds: TimeInterval
    let problem: String?

    var succeeded: Bool { problem == nil }
}

/// 協調器需要殼層做的兩件事。**故意只有兩件**。
///
/// 佇列、時鐘、逾時、心跳全部在協調器裡；「哪些分頁可以休眠」與「真的動手」
/// 在殼層。分開之後，前者可以用假 worker 在毫秒內測「一次只有一個」、
/// 「worker 不回應時佇列會不會卡死」—— 那兩件事在真機上要幾分鐘才驗得到，
/// 而且只得到一兩個樣本。
@MainActor
protocol HibernationWorker: AnyObject {
    /// 掃描：現在所有分頁的候選狀態（含守衛答案）。
    ///
    /// **非同步**（M3 C5）：四個守衛的答案要問頁面（JS），而問頁面一定是
    /// 非同步的。C3／C4 那時它是同步的，因為那時那四個守衛沒有來源、一律
    /// `.unknown` —— 而 `.unknown` 等於「不休眠」，所以產品當時其實永遠
    /// 不會休眠（那是對的，不是 bug）。
    func hibernationCandidates(now: Date) async -> [HibernationCandidate]

    /// 休眠一個分頁。**必須**在完成（或失敗、或逾時）之後呼叫 `completion`。
    func hibernate(_ id: UUID,
                   reason: String,
                   completion: @escaping @MainActor (HibernationResult) -> Void)
}

/// 背景分頁的休眠排程（M3 D3／D4）。
///
/// 三條規矩，每一條都對應一個具體的失敗：
///
/// 1. **一次只有一個在飛**。十個 `CloseBrowser` 同時送出，CEF 會在 browser
///    進程裡同步做十次 teardown —— 主執行緒停頓跟數量成正比。
/// 2. **掃描是一個 30 秒的時鐘，不是每個分頁一個 timer**。C4 吃過一次：
///    `Timer` 排了但從來沒有 fire，而所有測試都用顯式 flush，所以那條路
///    零覆蓋。這裡用 `asyncAfter` 單鏈（每次重排），並且有掃描計數器讓回歸
///    可以斷言「它真的在跑」。
/// 3. **worker 不回應就放手**。`OnBeforeClose` 3 秒不回來已經有另一條路
///    （worker 自己計時），但若 worker 連 completion 都不叫（例如它在等
///    一個永遠不來的回呼），佇列就會永遠停在「忙碌」。所以協調器自己也有一條
///    更寬的看門狗：超過就記一次 `unresponsive`、清掉忙碌、繼續下一輪。
@MainActor
final class HibernationCoordinator {

    struct Settings: Equatable {
        /// `SCOPE_HIB_OFF=1` 關掉（回歸與 soak 的預設）。
        var enabled = true
        var threshold = HibernationPolicy.defaultThreshold
        /// `SCOPE_HIB_SCAN`（秒）。診斷會調到 0.2–0.5。
        var scanInterval: TimeInterval = 30
        /// 等 `OnBeforeClose` 的上限（D3）。
        var closeTimeout: TimeInterval = 3
        /// worker 完全沒有回應的上限。刻意比 `closeTimeout` 寬：它包含
        /// 「寫 snapshot 檔」那一段（背景佇列，正常 < 100ms）。
        var watchdog: TimeInterval = 8
        /// `SCOPE_HIB_TRACE=1`：每次掃描都印一行。
        var trace = false

        static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Settings {
            var settings = Settings()
            if let value = environment["SCOPE_HIB_OFF"], !value.isEmpty, value != "0" {
                settings.enabled = false
            }
            if let seconds = environment["SCOPE_HIB_AFTER"].flatMap(Double.init) {
                // 負數當 0 —— 「不用等」。`SCOPE_HIB_AFTER=0` 是診斷的主要用法。
                settings.threshold = max(0, seconds)
            }
            if let seconds = environment["SCOPE_HIB_SCAN"].flatMap(Double.init) {
                // 低於 50ms 的掃描沒有意義（一次掃描本身就要遍歷全部分頁），
                // 而且會令診斷的 log 變成噪音。
                settings.scanInterval = max(0.05, seconds)
            }
            if let seconds = environment["SCOPE_HIB_CLOSE_TIMEOUT"].flatMap(Double.init) {
                settings.closeTimeout = max(0.05, seconds)
            }
            settings.trace = environment["SCOPE_HIB_TRACE"] != nil
            return settings
        }
    }

    private let worker: HibernationWorker
    var settings: Settings

    /// 診斷／回歸讀的計數。
    private(set) var scanCount = 0
    private(set) var hibernateCount = 0
    private(set) var failedCount = 0
    private(set) var unresponsiveCount = 0
    /// 同時在飛的最大值。**一定是 1** —— 大於 1 就代表 D3 壞了。
    private(set) var maxConcurrent = 0
    private(set) var lastScanAt: Date?
    private(set) var lastResult: HibernationResult?
    /// 上一輪掃描「為甚麼不睡」的理由（逐分頁）。守衛與門檻的斷言靠它。
    private(set) var lastKeeps: [UUID: KeepReason] = [:]
    private(set) var lastCandidateCount = 0

    private var running = false
    private var isBusy = false
    /// 一次掃描正在進行（等 JS 回覆）。**不可以重入** —— 掃描鏈每 30 秒
    /// 排一次，而一次掃描本身可能要 0.5 秒（問頁面）。沒有這個旗標的話，
    /// 慢的那一輪會與下一輪同時跑，兩輪各自挑一個分頁去休眠。
    private var isScanning = false
    private var inFlight: UUID?
    private var concurrent = 0
    private var scanToken = 0
    private var watchdogToken = 0

    init(worker: HibernationWorker, settings: Settings = .fromEnvironment()) {
        self.worker = worker
        self.settings = settings
    }

    var isEnabled: Bool { settings.enabled }
    var isHibernating: Bool { isBusy }
    var inFlightID: UUID? { inFlight }

    // MARK: - 生命週期

    func start() {
        guard settings.enabled else {
            NSLog("[scope] 休眠：已關閉（SCOPE_HIB_OFF）")
            return
        }
        guard !running else { return }
        running = true
        NSLog("[scope] 休眠：啟動（門檻 %.0fs、掃描 %.1fs）",
              settings.threshold, settings.scanInterval)
        scheduleNextScan()
    }

    func stop() {
        running = false
        scanToken += 1
        watchdogToken += 1
    }

    /// 立刻掃一次（診斷用；產品只靠時鐘）。
    func scanNow() {
        guard running else { return }
        scan()
    }

    // MARK: - 掃描

    private func scheduleNextScan() {
        guard running else { return }
        scanToken += 1
        let token = scanToken
        let delay = settings.scanInterval
        HibernationCoordinator.after(delay) { [weak self] in
            guard let self, self.running, self.scanToken == token else { return }
            self.scan()
            self.scheduleNextScan()
        }
    }

    private func scan() {
        // 有東西在飛就不掃。**不是**把它排隊 —— 掃描是週期性的，
        // 錯過一次 30 秒後還會再來，而排隊只會令「忙碌」的時間變長。
        guard !isBusy, !isScanning else {
            if settings.trace {
                NSLog("[scope] 休眠掃描：跳過（%@）",
                      isBusy ? "仍在休眠 \(inFlight.map { String($0.uuidString.prefix(8)) } ?? "?")"
                             : "上一次掃描未完成")
            }
            return
        }

        isScanning = true
        Task { [weak self] in
            guard let self else { return }
            let candidates = await self.worker.hibernationCandidates(now: Date())
            self.finishScan(candidates)
        }
    }

    /// 一次掃描的收尾：**唯一的** `isScanning = false` 出口。
    ///
    /// 為甚麼要一個獨立函式：逾時路徑（`scanAndWait` 的呼叫者被取消）、
    /// 正常路徑、以及日後的第三條路徑都要經過同一格，否則「忘記清旗標」
    /// 的症狀是休眠整個停掉，而完全沒有錯誤訊息。
    private func finishScan(_ candidates: [HibernationCandidate]) {
        isScanning = false
        // 這一輪等的時候被 `stop()` 了：不要再挑分頁。
        guard running else { return }
        apply(candidates)
    }

    /// 立刻掃一次並**等到決策完成**。
    ///
    /// 測試與診斷用。產品只有 `scan()`（fire-and-forget）：時鐘那條路徑
    /// 不需要等，也不應該等。但測試需要「掃完了沒有」這件事有一個 await。
    func scanAndWait() async {
        guard running, !isBusy, !isScanning else { return }
        isScanning = true
        let candidates = await worker.hibernationCandidates(now: Date())
        finishScan(candidates)
    }

    /// 拿到候選之後的決策與執行。**同步**：決策本身是純函數。
    private func apply(_ candidates: [HibernationCandidate]) {
        let now = Date()
        scanCount += 1
        lastScanAt = now
        lastCandidateCount = candidates.count
        lastKeeps = [:]

        var keeps: [UUID: KeepReason] = [:]
        for candidate in candidates {
            if case .keep(let reason) = HibernationPolicy.decide(isActive: candidate.isActive,
                                                                 idleFor: candidate.idleFor,
                                                                 threshold: settings.threshold,
                                                                 guards: candidate.guards) {
                keeps[candidate.id] = reason
            }
        }
        lastKeeps = keeps

        if settings.trace {
            NSLog("[scope] 休眠掃描 #%d：%d 個候選、%d 個保留", scanCount, candidates.count, keeps.count)
        }

        guard let id = HibernationPolicy.nextToHibernate(candidates, threshold: settings.threshold),
              let candidate = candidates.first(where: { $0.id == id }) else { return }
        begin(id: id, idleFor: candidate.idleFor)
    }

    private func begin(id: UUID, idleFor: TimeInterval) {
        isBusy = true
        inFlight = id
        concurrent += 1
        maxConcurrent = max(maxConcurrent, concurrent)

        let reason = Self.reason(idleFor: idleFor)
        NSLog("[scope] 休眠：%@（%@）", String(id.uuidString.prefix(8)), reason)

        watchdogToken += 1
        let token = watchdogToken
        HibernationCoordinator.after(settings.watchdog) { [weak self] in
            guard let self, self.watchdogToken == token, self.isBusy else { return }
            // 到了這裡代表 worker 連 completion 都沒有叫 —— 佇列本來會永遠卡住。
            self.unresponsiveCount += 1
            NSLog("[scope] 休眠：worker 超過 %.1fs 沒有回應（%@），放手繼續下一輪",
                  self.settings.watchdog, String(id.uuidString.prefix(8)))
            self.finish(HibernationResult(id: id, snapshotName: nil, closeAcknowledged: false,
                                          closeSeconds: 0, problem: "worker 沒有回應"))
        }

        worker.hibernate(id, reason: reason) { [weak self] result in
            self?.finish(result)
        }
    }

    private func finish(_ result: HibernationResult) {
        // 遲到的回報（看門狗已經放手）直接丟掉：它會把 `concurrent` 減成負數，
        // 而那個負數之後會令下一次休眠被誤判成「已經有東西在飛」。
        guard isBusy, result.id == inFlight else { return }
        watchdogToken += 1
        isBusy = false
        inFlight = nil
        concurrent = max(0, concurrent - 1)
        lastResult = result

        if result.succeeded {
            hibernateCount += 1
            if result.closeAcknowledged {
                NSLog("[scope] 休眠完成：%@（關閉回報 %.2fs、snapshot %@）",
                      String(result.id.uuidString.prefix(8)), result.closeSeconds,
                      result.snapshotName ?? "冇")
            } else {
                // 不算失敗：CEF 的 `OnBeforeClose` 沒有合約保證一定在 3 秒內。
                // 但一定要留下痕跡 —— 否則「關閉很慢」這件事會靜靜累積。
                NSLog("[scope] 休眠完成：%@（**沒有收到 OnBeforeClose**，等了 %.1fs；照樣當成功）",
                      String(result.id.uuidString.prefix(8)), result.closeSeconds)
            }
        } else {
            failedCount += 1
            NSLog("[scope] 休眠失敗：%@（%@）",
                  String(result.id.uuidString.prefix(8)), result.problem ?? "未說明")
        }
    }

    static func reason(idleFor: TimeInterval) -> String {
        let seconds = max(0, idleFor)
        if seconds < 90 {
            return String(format: "背景 %.1f 秒", seconds)
        }
        return String(format: "背景 %.1f 分鐘", seconds / 60)
    }

    // MARK: - 小工具

    /// `DispatchQueue.asyncAfter` 的 block 是 `@Sendable`，而這裡捕捉的是
    /// main-actor 的東西。包一層盒子 —— 與 `HibernateProbe.after` 同一個做法。
    private static func after(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        final class Box: @unchecked Sendable {
            let body: @MainActor () -> Void
            init(_ body: @escaping @MainActor () -> Void) { self.body = body }
        }
        let box = Box(body)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, seconds)) {
            MainActor.assumeIsolated { box.body() }
        }
    }
}
