import Content
import Foundation
import Testing

@testable import Browser
@testable import Shell

/// 佇列的三條規矩：一次只有一個、逾時不卡死、遲到的回報不會弄壞計數。
///
/// 這三件事在真機上要幾分鐘才驗到一次（而且只得到一兩個樣本）。
/// 用假 worker 之後，每一條都是毫秒級、決定性的。
@MainActor
struct HibernationCoordinatorTests {

    /// 假 worker：候選清單由測試填，`hibernate` 的行為由測試選。
    final class FakeWorker: HibernationWorker {

        enum Behaviour {
            /// 立即回報成功。
            case succeed
            /// 立即回報「沒有收到 OnBeforeClose」。
            case succeedWithoutAck
            /// 完全不回報（用來驗看門狗）。
            case neverRespond
            /// 回報失敗（分頁不見了）。
            case fail
        }

        var candidates: [HibernationCandidate] = []
        var behaviour: Behaviour = .succeed
        private(set) var calls: [(id: UUID, reason: String)] = []
        private(set) var completions: [HibernationResult] = []
        /// 留起來的 completion（`neverRespond` 之後測試可以手動叫它，驗「遲到的回報」）。
        private var pending: [@MainActor (HibernationResult) -> Void] = []
        /// 每一次 `hibernate` 被叫時，有幾個「已經叫了但未回報」。
        private(set) var concurrentAtCall: [Int] = []
        private var outstanding = 0

        func hibernationCandidates(now: Date) async -> [HibernationCandidate] { candidates }

        func hibernate(_ id: UUID,
                       reason: String,
                       completion: @escaping @MainActor (HibernationResult) -> Void) {
            calls.append((id, reason))
            outstanding += 1
            concurrentAtCall.append(outstanding)
            // 真的 store 在休眠之後就不會再是候選；假的也照做，
            // 否則同一個分頁會被 infinite 次選中。
            candidates.removeAll { $0.id == id }

            switch behaviour {
            case .succeed, .succeedWithoutAck, .fail:
                outstanding -= 1
                let result = HibernationResult(
                    id: id,
                    snapshotName: behaviour == .fail ? nil : "snap.png",
                    closeAcknowledged: behaviour == .succeed,
                    closeSeconds: 0.06,
                    problem: behaviour == .fail ? "測試失敗" : nil)
                completions.append(result)
                completion(result)
            case .neverRespond:
                pending.append { [weak self] result in
                    self?.outstanding -= 1
                    self?.completions.append(result)
                    completion(result)
                }
            }
        }

        /// 把最後一個未回報的完成掉（測「看門狗放手之後才回來」）。
        func completePendingLate(_ result: HibernationResult) {
            let closure = pending.popLast()
            closure?(result)
        }
    }

    private func candidate(_ id: UUID, idle: TimeInterval,
                           active: Bool = false,
                           verdict: GuardVerdict = .safe) -> HibernationCandidate {
        HibernationCandidate(id: id, isActive: active, idleFor: idle,
                             guards: .all(verdict))
    }

    private func settings(scan: TimeInterval = 60,
                          threshold: TimeInterval = 0,
                          watchdog: TimeInterval = 5) -> HibernationCoordinator.Settings {
        var settings = HibernationCoordinator.Settings()
        settings.enabled = true
        settings.scanInterval = scan
        settings.threshold = threshold
        settings.closeTimeout = 0.2
        settings.watchdog = watchdog
        return settings
    }

    // MARK: - 正常路徑

    @Test func 一次只休眠一個而且全部候選最後都會被處理() async {
        let worker = FakeWorker()
        let ids = (0..<3).map { _ in UUID() }
        // 三個都合格；idle 遞減，所以次序是 ids[0] → ids[1] → ids[2]。
        worker.candidates = [candidate(ids[0], idle: 3000),
                             candidate(ids[1], idle: 2000),
                             candidate(ids[2], idle: 1000)]
        let coordinator = HibernationCoordinator(worker: worker, settings: settings())
        coordinator.start()

        for _ in 0..<3 { await coordinator.scanAndWait() }

        #expect(worker.calls.map(\.id) == ids)
        #expect(worker.concurrentAtCall == [1, 1, 1], "任何一刻都只可以有一個在飛")
        #expect(coordinator.maxConcurrent == 1)
        #expect(coordinator.hibernateCount == 3)
        #expect(coordinator.failedCount == 0)
        #expect(coordinator.scanCount == 3)
        coordinator.stop()
    }

    @Test func 不夠久或者前台的分頁不會被叫() async {
        let worker = FakeWorker()
        worker.candidates = [candidate(UUID(), idle: 10),                    // 門檻 0 → 合格
                             candidate(UUID(), idle: 9999, active: true)]    // 前台 → 永不
        let coordinator = HibernationCoordinator(worker: worker,
                                                 settings: settings(threshold: 15 * 60))
        coordinator.start()
        await coordinator.scanAndWait()
        #expect(worker.calls.isEmpty)
        #expect(coordinator.hibernateCount == 0)
        coordinator.stop()
    }

    @Test func 守衛未知時保留而且理由記在lastKeeps() async {
        let worker = FakeWorker()
        let blocked = UUID()
        worker.candidates = [candidate(blocked, idle: 9999, verdict: .unknown)]
        let coordinator = HibernationCoordinator(worker: worker, settings: settings())
        coordinator.start()
        await coordinator.scanAndWait()

        #expect(worker.calls.isEmpty)
        #expect(coordinator.lastKeeps[blocked] == .guardBlocked(.playingMedia, .unknown))
        coordinator.stop()
    }

    @Test func 沒有收到OnBeforeClose仍然算成功() async {
        let worker = FakeWorker()
        worker.behaviour = .succeedWithoutAck
        worker.candidates = [candidate(UUID(), idle: 9999)]
        let coordinator = HibernationCoordinator(worker: worker, settings: settings())
        coordinator.start()
        await coordinator.scanAndWait()

        #expect(coordinator.hibernateCount == 1)
        #expect(coordinator.failedCount == 0)
        #expect(coordinator.lastResult?.closeAcknowledged == false)
        coordinator.stop()
    }

    @Test func 失敗會計入failed而不是hibernated() async {
        let worker = FakeWorker()
        worker.behaviour = .fail
        worker.candidates = [candidate(UUID(), idle: 9999)]
        let coordinator = HibernationCoordinator(worker: worker, settings: settings())
        coordinator.start()
        await coordinator.scanAndWait()

        #expect(coordinator.hibernateCount == 0)
        #expect(coordinator.failedCount == 1)
        #expect(coordinator.isHibernating == false)
        coordinator.stop()
    }

    // MARK: - 看門狗

    /// worker 連 completion 都不叫（例如它在等一個永遠不來的回呼）：
    /// 佇列本來會永遠停在「忙碌」，而症狀是「休眠了一次之後就再也不休眠」。
    @Test func worker不回應時看門狗放手而且下一輪照跑() async throws {
        let worker = FakeWorker()
        worker.behaviour = .neverRespond
        let first = UUID()
        let second = UUID()
        worker.candidates = [candidate(first, idle: 3000), candidate(second, idle: 2000)]
        var config = settings(watchdog: 0.1)
        config.scanInterval = 60
        let coordinator = HibernationCoordinator(worker: worker, settings: config)
        coordinator.start()
        await coordinator.scanAndWait()

        #expect(coordinator.isHibernating)
        try await Task.sleep(for: .milliseconds(400))

        #expect(coordinator.unresponsiveCount == 1)
        #expect(!coordinator.isHibernating, "逾時之後一定要放手，否則佇列永遠卡住")
        #expect(coordinator.hibernateCount == 0, "沒有回應不可以當成功")

        // 下一輪仍然可以動：這才是「不卡住」的真正意思。
        await coordinator.scanAndWait()
        #expect(worker.calls.map(\.id) == [first, second])
        coordinator.stop()
    }

    /// 看門狗放手之後才回來的回報：丟掉，而且**不可以**令計數變成負數、
    /// 也不可以把 `hibernateCount` 加一（那會令 G5 的算術看起來比實際好）。
    @Test func 遲到的回報會被丟掉() async throws {
        let worker = FakeWorker()
        worker.behaviour = .neverRespond
        let id = UUID()
        worker.candidates = [candidate(id, idle: 9999)]
        var config = settings(watchdog: 0.1)
        config.scanInterval = 60
        let coordinator = HibernationCoordinator(worker: worker, settings: config)
        coordinator.start()
        await coordinator.scanAndWait()
        try await Task.sleep(for: .milliseconds(300))
        #expect(coordinator.unresponsiveCount == 1)

        worker.completePendingLate(HibernationResult(id: id, snapshotName: "x.png",
                                                     closeAcknowledged: true,
                                                     closeSeconds: 9, problem: nil))
        #expect(coordinator.hibernateCount == 0, "看門狗已經放棄的那一次不可以補記成功")
        #expect(coordinator.isHibernating == false)
        #expect(coordinator.maxConcurrent == 1, "計數不可以變成負數")
        coordinator.stop()
    }

    // MARK: - 開關

    @Test func SCOPE_HIB_OFF_會令掃描完全不跑() async {
        let worker = FakeWorker()
        worker.candidates = [candidate(UUID(), idle: 9999)]
        var config = settings()
        config.enabled = false
        let coordinator = HibernationCoordinator(worker: worker, settings: config)
        coordinator.start()
        await coordinator.scanAndWait()
        #expect(coordinator.scanCount == 0)
        #expect(worker.calls.isEmpty)
    }

    @Test func 環境變數的解析() {
        let off = HibernationCoordinator.Settings.fromEnvironment(["SCOPE_HIB_OFF": "1"])
        #expect(!off.enabled)

        let after = HibernationCoordinator.Settings.fromEnvironment(["SCOPE_HIB_AFTER": "0"])
        #expect(after.threshold == 0)
        #expect(after.enabled)

        // 負數當 0：`SCOPE_HIB_AFTER=-5` 不應該令所有分頁永遠不合資格
        // （那會令診斷靜靜失效，而 log 上看起來一切正常）。
        let negative = HibernationCoordinator.Settings.fromEnvironment(["SCOPE_HIB_AFTER": "-5"])
        #expect(negative.threshold == 0)

        // 掃描間隔有下限：0 會變成忙等。
        let fast = HibernationCoordinator.Settings.fromEnvironment(["SCOPE_HIB_SCAN": "0"])
        #expect(fast.scanInterval >= 0.05)

        let defaulted = HibernationCoordinator.Settings.fromEnvironment([:])
        #expect(defaulted.enabled)
        #expect(defaulted.threshold == HibernationPolicy.defaultThreshold)
        #expect(defaulted.scanInterval == 30)
        #expect(defaulted.closeTimeout == 3)
    }

    @Test func reason_字串分得出秒與分鐘() {
        #expect(HibernationCoordinator.reason(idleFor: 15) == "背景 15.0 秒")
        #expect(HibernationCoordinator.reason(idleFor: 900) == "背景 15.0 分鐘")
        // 負數（時鐘跳回去）不可以印成「背景 -3.0 秒」。
        #expect(HibernationCoordinator.reason(idleFor: -3) == "背景 0.0 秒")
    }
}
