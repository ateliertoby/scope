import Foundation

/// 1Hz 的進程取樣器。
///
/// 三條設計限制（每一條都來自 M1/C5 的實測教訓）：
///
/// 1. **不可以在主執行緒取樣。** `bundleProcesses()` 要掃全部進程 + 每個進程兩次
///    syscall；放在主執行緒會直接卡住 Web 引擎。
/// 2. **第一個樣本沒有 CPU 數字。** CPU% 是「兩次樣本的差」，第一次沒有前值。
///    回 `nil` 而不是 0 —— 否則「剛開始量」會看起來像「沒有在用 CPU」。
/// 3. **`wall` 太短就不算百分比。** C5 吃過這個虧：最後一個樣本的 wall 只有
///    20ms，算出 124% 的假尖峰。低於 0.5 秒的區間直接跳過。
public final class ObservationSampler: @unchecked Sendable {

    public static let shared = ObservationSampler()

    /// 一個進程的原始取樣。
    ///
    /// 為什麼這裡自己定義一份而不是用 `Browser.ProcessResource`：
    /// `CEFContent` 不依賴 `Browser`（Browser 是純 tab 邏輯，引擎實作不應該
    /// 認識它）。由殼層做一次 5 行的轉換，換來的是依賴方向不會反過來。
    public struct SampledProcess: Sendable {
        public let pid: Int32
        public let role: String
        public let cpuPercent: Double?
        public let footprintBytes: UInt64
    }

    /// 單次取樣的耗時分佈。
    ///
    /// 為什麼要看分佈而不是只看最大：全掃那一次的代價與「系統上有多少進程」成正比
    /// （實測 24–105ms，視當時負載），而其餘時間只量十幾個 pid（約 0.4ms）。
    /// 用最大值判斷會得出「這個取樣器很貴」；用平均才答得出「它每秒吃多少」。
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

    /// 兩次樣本之間至少要這麼久才算 CPU%。見上面第 3 點。
    private static let minimumWindowNanoseconds: UInt64 = 500_000_000

    /// 每幾次樣本清一次死掉的 pid。
    private static let purgeEveryNTicks = 5

    /// 每幾次樣本重新掃一次全部進程。
    ///
    /// 為什麼不是每次都掃：`bundleProcesses()` 要對系統上**每一個** pid 呼叫
    /// `proc_pidpath`（這部機上約 500–800 個），實測一次 24–39ms。每秒做一次
    /// 等於常駐 2–4% 一個核心 —— 一個「觀測工具」自己不應該吃這麼多。
    /// 改成每 5 秒掃一次，其餘時間只量已知的十幾個 helper（一次約 1ms）。
    ///
    /// 新出現的 renderer 不會漏：它們會先透過握手報上 pid，那時直接加入清單，
    /// 不需要等下一次全掃。
    private static let fullScanEveryNTicks = 15

    private let queue = DispatchQueue(label: "app.scope.observation", qos: .utility)
    private let lock = NSLock()

    private var timer: DispatchSourceTimer?
    /// 追蹤中的進程：pid → 角色。角色只需查一次（要讀 argv，比 rusage 貴）。
    private var tracked: [Int32: String] = [:]
    /// 上一次全掃是第幾個 tick。用 optional 而不是 `Int.min` ——
    /// 用 `Int.min` 之後 `tickCount - lastFullScanTick` 會在第一次就溢位，
    /// Swift 的除錯版直接 trap（EXC_BREAKPOINT），整個 app 在第一個樣本就死。
    /// 這個 bug 是實測撞出來的（2026-11-02 21:21 的 crash report）。
    private var lastFullScanTick: Int?
    private var previous: [Int32: (cpuNanoseconds: UInt64, wallNanoseconds: UInt64)] = [:]
    private var processes: [SampledProcess] = []
    private var tickCount = 0
    private var lastTickMilliseconds: Double = 0
    private var maxTickMilliseconds: Double = 0
    private var sampledAt: Date?
    private var purgedPIDs: [Int32] = []
    /// 最近 120 次取樣的耗時（ms），用來算分佈。
    private var recentCosts: [Double] = []

    public init() {}

    /// 開始每秒取樣。重複呼叫是幂等的。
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

    /// 每 5 秒重建一次「要追蹤哪些進程」。見 `fullScanEveryNTicks`。
    private func refreshTrackedIfNeeded() {
        let isDue = lastFullScanTick.map { tickCount - $0 >= Self.fullScanEveryNTicks } ?? true
        if isDue {
            lastFullScanTick = tickCount
            // 角色（renderer／gpu／network…）要讀 argv（`KERN_PROCARGS2`），比
            // `proc_pidpath` 貴得多。**已經知道的不再問一次**：全掃只為「發現
            // 新的進程」，不是為「重新判斷舊的」。
            //
            // 這不是微觀優化：C0 加上角色判斷之後，全掃由 24–39ms 升到約 200ms，
            // 15 秒一次就吃掉 1.3% 一個核心 —— 一個觀察工具自己不應該這樣。
            // 取捨：同一個 pid 在兩次全掃之間若被系統回收再重用，角色會是舊的；
            // 但它必須仍然是「我們 bundle 裡的 helper」才會留在清單裡，
            // 而那種情況下的誤差只是分組顯示，不會影響總量。
            let previousRoles = tracked
            var refreshed: [Int32: String] = [:]
            for child in ProcessSampler.bundleProcesses() {
                refreshed[child.pid] = previousRoles[child.pid]
                    ?? ProcessSampler.role(pid: child.pid).rawValue
            }
            tracked = refreshed
        }

        // 握手報上來的 pid 立即加入，不等下一次全掃。新分頁的 renderer 就是
        // 靠這條在 1 秒內出現在數字裡，而不是要等最多 5 秒。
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

        // 死掉的進程從追蹤清單移除，否則它會一直留在這裡（rusage 每次都失敗），
        // 而 pid 一旦被系統重用，我們就會拿舊角色去解讀新進程。
        for pid in dead {
            tracked.removeValue(forKey: pid)
            next.removeValue(forKey: pid)
        }

        // 清掉已經不存在的 pid。不做這件事，映射表只會越長越大，而且
        // 一個「已經死掉的 pid 被系統重用」會讓歸因悄悄接到錯的進程。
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
