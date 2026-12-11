import Browser
import Content
import Foundation

/// `problem == nil` 才算成功。`closeAcknowledged == false` **不算失敗**：CEF 的 `OnBeforeClose` 可能遲到或不來。
struct HibernationResult: Equatable {
    let id: UUID
    let snapshotName: String?
    let closeAcknowledged: Bool
    let closeSeconds: TimeInterval
    let problem: String?

    var succeeded: Bool { problem == nil }
}

/// 協調器需要殼層做的兩件事；佇列、時鐘、逾時都在協調器裡，可以用假 worker 測試。
@MainActor
protocol HibernationWorker: AnyObject {
    /// 所有分頁的候選狀態。**非同步**：守衛的答案要問頁面（JS）。
    func hibernationCandidates(now: Date) async -> [HibernationCandidate]

    /// **必須**在完成、失敗或逾時之後呼叫 `completion`。
    func hibernate(_ id: UUID,
                   reason: String,
                   completion: @escaping @MainActor (HibernationResult) -> Void)
}

/// 背景分頁的休眠排程：
///
/// 1. **一次只有一個在飛**：同時關多個 browser 會令主執行緒停頓。
/// 2. **只有一個掃描時鐘**，不是每個分頁一個 timer；用 `asyncAfter` 逐次重排。
/// 3. **worker 不回應就放手**：看門狗到時記一次 `unresponsive`，佇列不會永遠忙碌。
@MainActor
final class HibernationCoordinator {

    struct Settings: Equatable {
        /// `SCOPE_HIB_OFF=1` 關掉。
        var enabled = true
        var threshold = HibernationPolicy.defaultThreshold
        /// `SCOPE_HIB_SCAN`（秒）。
        var scanInterval: TimeInterval = 30
        /// 等 `OnBeforeClose` 的上限。
        var closeTimeout: TimeInterval = 3
        /// worker 完全沒有回應的上限。要比 `closeTimeout` 寬：它包含寫 snapshot 檔。
        var watchdog: TimeInterval = 8
        /// `SCOPE_HIB_TRACE=1`。
        var trace = false

        static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Settings {
            var settings = Settings()
            if let value = environment["SCOPE_HIB_OFF"], !value.isEmpty, value != "0" {
                settings.enabled = false
            }
            if let seconds = environment["SCOPE_HIB_AFTER"].flatMap(Double.init) {
                // 負數當 0（不用等）。
                settings.threshold = max(0, seconds)
            }
            if let seconds = environment["SCOPE_HIB_SCAN"].flatMap(Double.init) {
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

    /// 診斷用的計數。
    private(set) var scanCount = 0
    private(set) var hibernateCount = 0
    private(set) var failedCount = 0
    private(set) var unresponsiveCount = 0
    /// 同時在飛的最大值，**一定是 1**。
    private(set) var maxConcurrent = 0
    private(set) var lastScanAt: Date?
    private(set) var lastResult: HibernationResult?
    /// 上一輪掃描每個分頁不休眠的理由。
    private(set) var lastKeeps: [UUID: KeepReason] = [:]
    private(set) var lastCandidateCount = 0

    private var running = false
    private var isBusy = false
    /// 掃描進行中（等 JS 回覆），**不可以重入**，否則兩輪會各自挑分頁去休眠。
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

    /// 診斷用；產品只靠時鐘。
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
        // 有東西在飛就跳過，不排隊；下一輪還會再來。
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

    /// **唯一的** `isScanning = false` 出口；漏清旗標會令休眠整個停掉。
    private func finishScan(_ candidates: [HibernationCandidate]) {
        isScanning = false
        // 等待期間被 `stop()` 了。
        guard running else { return }
        apply(candidates)
    }

    /// 測試與診斷用：掃一次並**等到決策完成**。
    func scanAndWait() async {
        guard running, !isBusy, !isScanning else { return }
        isScanning = true
        let candidates = await worker.hibernationCandidates(now: Date())
        finishScan(candidates)
    }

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
            // worker 沒有呼叫 completion，佇列本來會永遠卡住。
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
        // 看門狗已經放手，遲到的回報要丟掉，否則 `concurrent` 會變成負數。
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
                // 不算失敗，但要留下痕跡。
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

    /// block 是 `@Sendable`，用盒子帶 main-actor 的 closure 過去。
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
