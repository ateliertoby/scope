import Foundation
import Testing

import Browser

/// M3 C1：休眠的決策。
///
/// 這一層沒有一行 AppKit、沒有時鐘、沒有 I/O —— 全部價值在這裡：七個守衛 ×
/// 三種答案 × 邊界值，在毫秒內窮舉完，而在真機上驗同一個結論要 15 分鐘一個樣本。
///
/// 每一條「不休眠」旁邊都有一條「休眠」，否則「全部都不休眠」也會全綠
/// （M1.5 的 find 診斷就是這樣騙過我一次）。
@Suite("休眠決策：七個守衛與門檻")
struct HibernationPolicyTests {

    private let threshold: TimeInterval = 15 * 60

    private func decide(
        _ guards: GuardState,
        idleFor: TimeInterval,
        isActive: Bool = false,
        threshold: TimeInterval? = nil
    ) -> HibernationDecision {
        HibernationPolicy.decide(isActive: isActive,
                                 idleFor: idleFor,
                                 threshold: threshold ?? self.threshold,
                                 guards: guards)
    }

    // MARK: - 決策表

    @Test("決策表：七個守衛 × 安全／不安全／未知，共 21 格")
    func decisionTable() {
        for guardName in HibernationGuard.allCases {
            for verdict in GuardVerdict.allCases {
                var guards = GuardState.all(.safe)
                guards.set(guardName, verdict)
                let decision = decide(guards, idleFor: 1000)
                switch verdict {
                case .safe:
                    #expect(decision == .hibernate,
                            "\(guardName.rawValue)=safe 且其餘全安全 → 應該休眠")
                case .unsafe, .unknown:
                    // 理由要**指名道姓**：只斷言「有 keep」的話，一個永遠回
                    // `.keep(.activeTab)` 的實作也會全綠。
                    #expect(decision == .keep(.guardBlocked(guardName, verdict)),
                            "\(guardName.rawValue)=\(verdict.rawValue) → 應該被它擋住")
                }
            }
        }
    }

    @Test("未知 → 不休眠（白名單，D5）")
    func unknownNeverHibernates() {
        // 這是整份計劃最重要的一條語義：答不出來就不動手。
        // 反過來（未知＝放行）的後果是「JS 卡死的頁被當成靜止頁拆掉」。
        #expect(decide(.unanswered, idleFor: 1_000_000) == .keep(.guardBlocked(.playingMedia, .unknown)))
    }

    @Test("未設定的守衛等於未知（忘了問 ≠ 安全）")
    func missingGuardIsUnknown() {
        let guards = GuardState.all(.safe)
        // 刻意「漏掉」最後一個：模擬新加守衛但未接線。
        var without = GuardState([(HibernationGuard.playingMedia, .safe),
                                  (HibernationGuard.unsubmittedForm, .safe),
                                  (HibernationGuard.activeDownload, .safe),
                                  (HibernationGuard.findBar, .safe),
                                  (HibernationGuard.loading, .safe),
                                  (HibernationGuard.postResultPage, .safe)])
        #expect(without.verdict(for: .jsDialog) == .unknown)
        #expect(!without.isAllSafe)
        #expect(decide(without, idleFor: 1_000_000)
                == .keep(.guardBlocked(.jsDialog, .unknown)))
        without.set(.jsDialog, .safe)
        #expect(decide(without, idleFor: 1_000_000) == .hibernate)
        #expect(guards.isAllSafe)
    }

    @Test("多個守衛同時攔：明確的不安全優先於未知")
    func firstBlockerIsDeterministic() {
        // C5 之後的規則：**先找明確不安全，再找未知**，兩輪各自依宣告次序。
        // 這一條在 C5 之前是「一輪掃完、依宣告次序」—— 但那個規則會把
        // 「有一個 alert 開著」講成「未知：playingMedia」（alert 阻塞了
        // renderer，於是媒體那一條答不出來），令人去看錯的地方。
        var guards = GuardState.all(.safe)
        guards.set(.jsDialog, .unsafe)
        guards.set(.loading, .unknown)
        #expect(decide(guards, idleFor: 1000) == .keep(.guardBlocked(.jsDialog, .unsafe)))

        // 兩個都是不安全時，仍然是宣告次序（playingMedia 先於 activeDownload）。
        var twoUnsafe = GuardState.all(.safe)
        twoUnsafe.set(.activeDownload, .unsafe)
        twoUnsafe.set(.playingMedia, .unsafe)
        #expect(decide(twoUnsafe, idleFor: 1000)
                == .keep(.guardBlocked(.playingMedia, .unsafe)))

        // 全部未知時，第一個未知仍然是 playingMedia —— 未知那一輪也固定。
        let allUnknown = GuardState.all(.unknown)
        #expect(decide(allUnknown, idleFor: 1000)
                == .keep(.guardBlocked(.playingMedia, .unknown)))

        // 對照：只有未知、沒有不安全，仍然不動搖。
        var other = GuardState.all(.safe)
        other.set(.jsDialog, .unknown)
        other.set(.playingMedia, .unknown)
        #expect(decide(other, idleFor: 1000) == .keep(.guardBlocked(.playingMedia, .unknown)))
    }

    @Test("不安全與未知的理由要分得開")
    func unsafeAndUnknownAreDistinguishable() {
        var unsafe = GuardState.all(.safe)
        unsafe.set(.playingMedia, .unsafe)
        var unknown = GuardState.all(.safe)
        unknown.set(.playingMedia, .unknown)
        // 決策一樣（都不休眠），但理由不同 —— 否則 log 上看不出
        // 「它真的在播片」與「我們問不到」的分別，而兩者的處理完全相反。
        #expect(decide(unsafe, idleFor: 1000) == .keep(.guardBlocked(.playingMedia, .unsafe)))
        #expect(decide(unknown, idleFor: 1000) == .keep(.guardBlocked(.playingMedia, .unknown)))
        guard case .keep(let a) = decide(unsafe, idleFor: 1000) else { Issue.record("應該 keep"); return }
        guard case .keep(let b) = decide(unknown, idleFor: 1000) else { Issue.record("應該 keep"); return }
        #expect(a.summary != b.summary, "兩者的 log 字串不可以一樣：\(a.summary) / \(b.summary)")
        #expect(a.summary.contains("擋住"))
        #expect(b.summary.contains("未知"))
    }

    // MARK: - 門檻邊界

    @Test("剛好等於門檻 → 可以休眠；差 1 毫秒 → 不可以")
    func thresholdBoundary() {
        #expect(decide(.all(.safe), idleFor: threshold) == .hibernate)
        #expect(decide(.all(.safe), idleFor: threshold - 0.001)
                == .keep(.tooRecent(idle: threshold - 0.001, threshold: threshold)))
    }

    @Test("門檻 0＝不用等（診斷用的 SCOPE_HIB_AFTER=0）")
    func zeroThreshold() {
        #expect(decide(.all(.safe), idleFor: 0, threshold: 0) == .hibernate)
        // 但守衛仍然有效 —— 門檻 0 不是「無條件休眠」。
        var guards = GuardState.all(.safe)
        guards.set(.loading, .unsafe)
        #expect(decide(guards, idleFor: 0, threshold: 0) == .keep(.guardBlocked(.loading, .unsafe)))
    }

    @Test("負門檻當 0（不令所有分頁永遠不合資格）")
    func negativeThreshold() {
        #expect(decide(.all(.safe), idleFor: 0, threshold: -10) == .hibernate)
    }

    // MARK: - 時間的壞資料

    @Test("idle 是負數（時鐘被跳回去）→ 不夠久，不是很久")
    func negativeIdle() {
        let decision = decide(.all(.safe), idleFor: -5)
        #expect(decision == .keep(.tooRecent(idle: -5, threshold: threshold)))
        // 理由要保留原始的負數：那是「時鐘跳了」的唯一證據。
        guard case .keep(.tooRecent(let reported, _)) = decision else {
            Issue.record("應該 tooRecent"); return
        }
        #expect(reported == -5)
    }

    @Test("NaN 與無限大 → 不休眠（無法判斷 ≠ 很久沒動）")
    func nonFiniteIdle() {
        #expect(decide(.all(.safe), idleFor: .nan) != .hibernate)
        #expect(decide(.all(.safe), idleFor: .infinity) != .hibernate)
        // 對照：有限但極大的值可以休眠 —— 「很久」與「壞值」要分得開。
        #expect(decide(.all(.safe), idleFor: 1e9) == .hibernate)
    }

    // MARK: - 前台

    @Test("前台分頁永不休眠，即使 idle = 10^9 而且守衛全部安全")
    func activeTabNeverHibernates() {
        #expect(decide(.all(.safe), idleFor: 1e9, isActive: true) == .keep(.activeTab))
    }

    @Test("前台優先於守衛：理由要是「前景」，不是某個守衛")
    func activeTabWinsOverGuards() {
        // 這一條防的是「先檢查守衛」的寫法 —— 那種實作在畫面上完全正常，
        // 但面板會對一個正常的前景分頁說「擋住：playingMedia」。
        #expect(decide(.unanswered, idleFor: 1e9, isActive: true) == .keep(.activeTab))
    }

    // MARK: - 一次只挑一個（D3）

    @Test("掃描：挑最久沒動的那一個")
    func picksLongestIdle() {
        let a = UUID(), b = UUID(), c = UUID()
        var blocked = GuardState.all(.safe)
        blocked.set(.findBar, .unsafe)
        let chosen = HibernationPolicy.nextToHibernate([
            HibernationCandidate(id: a, isActive: false, idleFor: 1000, guards: .all(.safe)),
            HibernationCandidate(id: b, isActive: false, idleFor: 3000, guards: .all(.safe)),
            HibernationCandidate(id: c, isActive: false, idleFor: 2000, guards: blocked),
        ], threshold: threshold)
        #expect(chosen == b)
    }

    @Test("掃描：沒有合格的就回 nil（不是回第一個）")
    func nothingEligible() {
        let a = UUID(), b = UUID()
        let chosen = HibernationPolicy.nextToHibernate([
            HibernationCandidate(id: a, isActive: false, idleFor: 100, guards: .all(.safe)),
            HibernationCandidate(id: b, isActive: false, idleFor: 200, guards: .unanswered),
        ], threshold: threshold)
        #expect(chosen == nil)
        #expect(HibernationPolicy.nextToHibernate([], threshold: threshold) == nil)
    }

    @Test("掃描：idle 最大的那個如果是前台，也不能被選")
    func activeNeverChosen() {
        let active = UUID(), background = UUID()
        let chosen = HibernationPolicy.nextToHibernate([
            HibernationCandidate(id: active, isActive: true, idleFor: 1e9, guards: .all(.safe)),
            HibernationCandidate(id: background, isActive: false, idleFor: 1000, guards: .all(.safe)),
        ], threshold: threshold)
        #expect(chosen == background)
    }

    @Test("掃描：同分時決定性（同一組輸入永遠同一個答案）")
    func tieIsDeterministic() {
        let a = UUID(), b = UUID()
        let smaller = [a, b].min { $0.uuidString < $1.uuidString }!
        let candidates = [
            HibernationCandidate(id: a, isActive: false, idleFor: 2000, guards: .all(.safe)),
            HibernationCandidate(id: b, isActive: false, idleFor: 2000, guards: .all(.safe)),
        ]
        #expect(HibernationPolicy.nextToHibernate(candidates, threshold: threshold) == smaller)
        // 反轉輸入次序，答案不可以變 —— 否則回歸會間中紅，而那種紅查不出原因。
        #expect(HibernationPolicy.nextToHibernate(Array(candidates.reversed()), threshold: threshold) == smaller)
    }
}
