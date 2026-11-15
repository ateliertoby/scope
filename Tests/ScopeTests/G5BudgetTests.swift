import Foundation
import Testing

import Browser

/// M3 C8：G5 的判定。
///
/// 為甚麼值得為「一條 if」寫測試：真機上一次量測要三十幾分鐘，而這條 if
/// 有五個分支 ——「前提不成立」、「PASS」、「無法判定」、「未達標」、「FAIL」。
/// 除了 PASS，其餘四個在正常情況下永遠不會出現，也就是說它們在真機上
/// **不可能**被驗證。而它們正是「報了一個很漂亮的數字」的那些路徑。
///
/// 門檻（30MB／60MB）來自 `docs/plans/M3.md` §4 與 §8.2，是**先寫死**的。
/// 判定用的是 `B − C`（同樣的快取，只差有沒有那九個休眠分頁），不是計劃
/// 原本寫的 `B − A` —— 理由與實測數字在 `G5Budget` 的檔頭。
@Suite("G5：額外記憶體的判定")
struct G5BudgetTests {

    private static let mb: UInt64 = 1_048_576

    private func measurement(
        fresh: UInt64 = 280,
        hibernated: UInt64,
        closed: UInt64,
        drift: Int64 = 0,
        hibernatedTabs: Int = 9,
        expected: Int = 9,
        activeIsEngine: Bool = true,
        tabCount: Int = 10,
        expectedTabs: Int = 10,
        decoded: UInt64 = 0
    ) -> G5Budget.Measurement {
        G5Budget.Measurement(freshSingleTab: fresh * Self.mb,
                             hibernated: hibernated * Self.mb,
                             closedSingleTab: closed * Self.mb,
                             driftBytes: drift * Int64(Self.mb),
                             hibernatedTabs: hibernatedTabs,
                             expectedHibernatedTabs: expected,
                             activeIsEngine: activeIsEngine,
                             tabCount: tabCount,
                             expectedTabCount: expectedTabs,
                             decodedBytesIfHeld: decoded * Self.mb)
    }

    @Test("判定用 B−C：快取一樣、只差九個休眠分頁")
    func extraIsBMinusC() {
        let m = measurement(fresh: 284, hibernated: 448, closed: 447)
        #expect(m.extra == 1 * Int64(Self.mb))
        // B−A 是「去過九個站本身的成本」，**不是**休眠的成本。
        #expect(m.visitCost == 164 * Int64(Self.mb))
        guard case .pass(let extra) = G5Budget.judge(m) else {
            Issue.record("應該 PASS：\(G5Budget.judge(m))")
            return
        }
        #expect(extra == 1 * Int64(Self.mb))
    }

    @Test("每個分頁：9MB／9 個 = 1.0MB")
    func perTab() {
        let m = measurement(hibernated: 448, closed: 439)
        #expect(abs(m.perTabMegabytes - 1.0) < 0.001)
    }

    @Test("29MB 而且 C 相位穩定 → PASS")
    func passesUnderThirty() {
        let m = measurement(hibernated: 448, closed: 419, drift: 0)
        guard case .pass = G5Budget.judge(m) else {
            Issue.record("應該 PASS：\(G5Budget.judge(m))")
            return
        }
    }

    @Test("剛好 30MB 就唔算 PASS（門檻是嚴格小於）")
    func exactlyThirtyIsNotPass() {
        let m = measurement(hibernated: 448, closed: 418)
        guard case .belowTarget = G5Budget.judge(m) else {
            Issue.record("30MB 不應該 PASS：\(G5Budget.judge(m))")
            return
        }
    }

    @Test("量到 20MB，但 C 相位漂移 +15MB → 無法判定（不當 PASS）")
    func driftMakesItInconclusive() {
        let m = measurement(hibernated: 448, closed: 428, drift: 15)
        guard case .inconclusive(let extra, let worstCase) = G5Budget.judge(m) else {
            Issue.record("應該無法判定：\(G5Budget.judge(m))")
            return
        }
        #expect(extra == 20 * Int64(Self.mb))
        #expect(worstCase == 35 * Int64(Self.mb))
    }

    @Test("漂移是負數（C 相位仍在回落）：不會令判定變嚴格")
    func negativeDriftIsIgnored() {
        let m = measurement(hibernated: 448, closed: 428, drift: -30)
        guard case .pass = G5Budget.judge(m) else {
            Issue.record("負漂移應該仍然 PASS：\(G5Budget.judge(m))")
            return
        }
    }

    @Test("45MB → 未達標")
    func belowTarget() {
        let m = measurement(hibernated: 448, closed: 403, drift: 0)
        guard case .belowTarget(let extra) = G5Budget.judge(m) else {
            Issue.record("應該未達標：\(G5Budget.judge(m))")
            return
        }
        #expect(extra == 45 * Int64(Self.mb))
    }

    @Test("61MB → FAIL（代表休眠只關了畫面）")
    func failsAboveSixty() {
        let m = measurement(hibernated: 448, closed: 387)
        guard case .fail(let extra) = G5Budget.judge(m) else {
            Issue.record("應該 FAIL：\(G5Budget.judge(m))")
            return
        }
        #expect(extra == 61 * Int64(Self.mb))
    }

    @Test("差值是負數：照實報 PASS，但數字要保留負號")
    func negativeExtraIsReported() {
        let m = measurement(hibernated: 448, closed: 450)
        guard case .pass(let extra) = G5Budget.judge(m) else {
            Issue.record("負差值應該仍然 PASS：\(G5Budget.judge(m))")
            return
        }
        #expect(extra == -2 * Int64(Self.mb))
        #expect(m.perTabMegabytes < 0)
    }

    @Test("空集合對照：只休眠了 8 個 → 前提失敗，不是 PASS")
    func premiseFailsWhenNotEnoughHibernated() {
        let m = measurement(hibernated: 448, closed: 447, hibernatedTabs: 8)
        guard case .premiseFailed(let why) = G5Budget.judge(m) else {
            Issue.record("應該前提失敗：\(G5Budget.judge(m))")
            return
        }
        #expect(why.contains("8"))
    }

    @Test("空集合對照：期望 0 個休眠 → 前提失敗（這個量法沒有定義）")
    func premiseFailsWithZeroExpected() {
        let m = measurement(hibernated: 448, closed: 447, hibernatedTabs: 0, expected: 0)
        guard case .premiseFailed = G5Budget.judge(m) else {
            Issue.record("應該前提失敗：\(G5Budget.judge(m))")
            return
        }
    }

    @Test("前台不是引擎 → 前提失敗（1 個 active 的基準量錯了）")
    func premiseFailsWhenActiveIsNotEngine() {
        let m = measurement(hibernated: 448, closed: 447, activeIsEngine: false)
        guard case .premiseFailed(let why) = G5Budget.judge(m) else {
            Issue.record("應該前提失敗：\(G5Budget.judge(m))")
            return
        }
        #expect(why.contains("前台"))
    }

    @Test("分頁數不對 → 前提失敗")
    func premiseFailsOnTabCount() {
        let m = measurement(hibernated: 448, closed: 447, tabCount: 9)
        guard case .premiseFailed(let why) = G5Budget.judge(m) else {
            Issue.record("應該前提失敗：\(G5Budget.judge(m))")
            return
        }
        #expect(why.contains("分頁"))
    }

    @Test("冇第三相位 → 前提失敗（分不出快取與休眠）")
    func premiseFailsWithoutThirdPhase() {
        let m = measurement(hibernated: 448, closed: 0)
        guard case .premiseFailed(let why) = G5Budget.judge(m) else {
            Issue.record("應該前提失敗：\(G5Budget.judge(m))")
            return
        }
        #expect(why.contains("第三相位"))
    }

    @Test("解碼份額：9 張 14MB 的圖如果全部留住，量到的份額要遠低於 1")
    func decodedFraction() {
        let m = measurement(hibernated: 448, closed: 438, decoded: 126)
        guard let fraction = m.decodedFraction else {
            Issue.record("應該算得出份額")
            return
        }
        #expect(abs(fraction - 10.0 / 126.0) < 0.005)
        // 沒有快照（decoded = 0）時份額是 nil，不是 0 —— 「量不到」與「量到 0」不同。
        #expect(measurement(hibernated: 448, closed: 447).decodedFraction == nil)
    }

    @Test("每一種判定都有一句人話，而且分得出彼此")
    func summariesAreDistinct() {
        let cases: [G5Budget.Verdict] = [
            .premiseFailed("只有 8 個休眠"),
            .pass(extra: 10),
            .inconclusive(extra: 20, worstCase: 35),
            .belowTarget(extra: 45),
            .fail(extra: 61),
        ]
        let m = measurement(hibernated: 448, closed: 447)
        let lines = cases.map { G5Budget.summary(m, verdict: $0) }
        #expect(Set(lines).count == cases.count)
        #expect(lines[0].contains("前提失敗"))
        #expect(lines[1].contains("PASS"))
        #expect(lines[2].contains("無法判定"))
        #expect(lines[3].contains("未達標"))
        #expect(lines[4].contains("FAIL"))
        // PASS 那一句一定要同時講「去過九個站本身的成本」，否則讀的人會
        // 把 B−A 當成休眠的成本（第一版就是這樣讀錯）。
        #expect(lines[1].contains("與休眠無關"))
    }
}
