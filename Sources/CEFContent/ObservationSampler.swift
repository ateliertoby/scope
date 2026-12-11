import Foundation

/// 1Hz 的進程取樣器，在背景佇列執行（取樣太慢，不可以放在主執行緒）。
/// CPU% 是兩次樣本的差：第一個樣本、或區間短於 0.5 秒時為 `nil`，不是 0。
public final class ObservationSampler: @unchecked Sendable {

    public static let shared = ObservationSampler()

    /// 一個進程的原始取樣。`CEFContent` 不依賴 `Browser`，由殼層轉換成 `Browser.ProcessResource`。
    public struct SampledProcess: Sendable {
        public let pid: Int32
        public let role: String
        public let cpuPercent: Double?
        public let footprintBytes: UInt64
    }

    /// 單次取樣的耗時分佈。全掃那一次遠比其餘慢，所以不能只看最大值。
    public struct Cost: Sendable {
        public let samples: Int
        public let medianMilliseconds: Double
        public let p95Milliseconds: Double
        public let maxMilliseconds: Double
        public let averageMilliseconds: Double
    }

    public struct Snapshot: Sendable {
        public let processes: [SampledProcess]
        public let tickCount: Int
        public let lastTickMilliseconds: Double
        public let maxTickMilliseconds: Double
        public let cost: Cost
        public let sampledAt: Date?
        public let purgedPIDs: [Int32]
    }

    /// 兩次樣本之間至少要這麼久才算 CPU%，避免過短的區間造成假尖峰。
    private static let minimumWindowNanoseconds: UInt64 = 500_000_000

    /// 每幾次樣本清一次死掉的 pid。
    private static let purgeEveryNTicks = 5

    /// 每幾次樣本重新掃一次全部進程。全掃要對系統上每個 pid 呼叫 `proc_pidpath`，所以不每次做；
    /// 新的 renderer 會透過握手立即加入，不必等全掃。
    private static let fullScanEveryNTicks = 15

    private let queue = DispatchQueue(label: "app.scope.observation", qos: .utility)
    private let lock = NSLock()

    private var timer: DispatchSourceTimer?
    /// 追蹤中的進程：pid → 角色。角色要讀 argv，只查一次。
    private var tracked: [Int32: String] = [:]
    /// 上一次全掃是第幾個 tick。不可以用 `Int.min` 當初值：相減會溢位而 trap。
    private var lastFullScanTick: Int?
    private var previous: [Int32: (cpuNanoseconds: UInt64, wallNanoseconds: UInt64)] = [:]
    private var processes: [SampledProcess] = []
    private var tickCount = 0
    private var lastTickMilliseconds: Double = 0
    private var maxTickMilliseconds: Double = 0
    private var sampledAt: Date?
    private var purgedPIDs: [Int32] = []
    /// 最近 120 次取樣的耗時（ms）。
    private var recentCosts: [Double] = []

    public init() {}

    /// 重複呼叫是幂等的。
    public func start(interval: TimeInterval = 1.0) {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                self?.sampleOnce()
            }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    public func current() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(processes: processes,
                        tickCount: tickCount,
                        lastTickMilliseconds: lastTickMilliseconds,
                        maxTickMilliseconds: maxTickMilliseconds,
                        cost: costLocked(),
                        sampledAt: sampledAt,
                        purgedPIDs: purgedPIDs)
    }

    /// 呼叫前必須已持有 `lock`。
    private func costLocked() -> Cost {
        guard !recentCosts.isEmpty else {
            return Cost(samples: 0, medianMilliseconds: 0, p95Milliseconds: 0,
                        maxMilliseconds: 0, averageMilliseconds: 0)
        }
        let sorted = recentCosts.sorted()
        let p95Index = min(sorted.count - 1, Int(Double(sorted.count) * 0.95))
        return Cost(samples: sorted.count,
                    medianMilliseconds: sorted[sorted.count / 2],
                    p95Milliseconds: sorted[p95Index],
                    maxMilliseconds: sorted.last ?? 0,
                    averageMilliseconds: sorted.reduce(0, +) / Double(sorted.count))
    }

    // MARK: - 取樣

    private func refreshTrackedIfNeeded() {
        let isDue = lastFullScanTick.map { tickCount - $0 >= Self.fullScanEveryNTicks } ?? true
        if isDue {
            lastFullScanTick = tickCount
            // 沿用已知的角色：讀 argv 比 `proc_pidpath` 貴得多。
            // 代價是 pid 在兩次全掃之間被另一個 helper 重用時，角色會暫時是舊的。
            let previousRoles = tracked
            var refreshed: [Int32: String] = [:]
            for child in ProcessSampler.bundleProcesses() {
                refreshed[child.pid] = previousRoles[child.pid]
                    ?? ProcessSampler.role(pid: child.pid).rawValue
            }
            tracked = refreshed
        }

        // 握手報上來的 pid 立即加入，不等下一次全掃。
        for pid in Set(Observation.rendererPIDsByBrowser.values.joined()) where tracked[pid] == nil {
            tracked[pid] = ProcessSampler.role(pid: pid).rawValue
        }
    }

    private func sampleOnce() {
        let started = DispatchTime.now().uptimeNanoseconds
        refreshTrackedIfNeeded()

        var next: [Int32: (cpuNanoseconds: UInt64, wallNanoseconds: UInt64)] = [:]
        var snapshot: [SampledProcess] = []
        var purged: [Int32] = []
        var dead: [Int32] = []

        for (pid, role) in tracked {
            guard let usage = ProcessSampler.usage(pid: pid) else {
                dead.append(pid)
                continue
            }
            var cpuPercent: Double?
            if let previousSample = previous[pid] {
                let cpuDelta = usage.cpuTime > previousSample.cpuNanoseconds
                    ? usage.cpuTime - previousSample.cpuNanoseconds
                    : 0
                let wallDelta = started > previousSample.wallNanoseconds
                    ? started - previousSample.wallNanoseconds
                    : 0
                if wallDelta >= Self.minimumWindowNanoseconds {
                    cpuPercent = Double(cpuDelta) / Double(wallDelta) * 100.0
                }
            }
            next[pid] = (usage.cpuTime, started)
            snapshot.append(SampledProcess(
                pid: pid,
                role: role,
                cpuPercent: cpuPercent,
                footprintBytes: usage.footprint
            ))
        }

        // 移除死掉的進程，否則 pid 被重用時會套用舊角色。
        for pid in dead {
            tracked.removeValue(forKey: pid)
            next.removeValue(forKey: pid)
        }

        // 同步清掉握手映射表裡已死的 pid。
        if tickCount % Self.purgeEveryNTicks == 0 {
            let alive = Set(next.keys)
            let referenced = Set(Observation.rendererPIDsByBrowser.values.joined())
            for pid in referenced.subtracting(alive) {
                Observation.removePID(pid)
                purged.append(pid)
            }
        }

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        lock.lock()
        processes = snapshot
        previous = next
        tickCount += 1
        lastTickMilliseconds = elapsed
        maxTickMilliseconds = max(maxTickMilliseconds, elapsed)
        recentCosts.append(elapsed)
        if recentCosts.count > 120 {
            recentCosts.removeFirst(recentCosts.count - 120)
        }
        sampledAt = Date()
        purgedPIDs = purged
        lock.unlock()
    }
}
