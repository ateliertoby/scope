import Testing
import Foundation
@testable import Browser

/// 一次還原的時序（M3 C4）。
///
/// 這裡驗的不是「有冇還原」，而是**次序**：D7 要求「先 snapshot、後引擎」，
/// 而次序錯了沒有任何症狀 —— 只有使用者見到一片白。所以次序要能被斷言。
///
/// 注意：`#expect(t.record(...))` 編不過 —— macro 會把 `t` 收進一個閉包，
/// 而 `record` 是 mutating。所以每次都要先寫進一個區域變數。
@Suite("還原時序")
struct WakeTraceTests {

    private func trace(startedAt: Date = Date(timeIntervalSince1970: 1000)) -> WakeTrace {
        WakeTrace(tabID: UUID(), startedAt: startedAt)
    }

    @Test("正常的次序沒有問題")
    func healthyOrdering() {
        var t = trace()
        let base = t.startedAt
        let a = t.record(.snapshotShown, at: base)
        let b = t.record(.engineCreated, at: base.addingTimeInterval(0.001))
        let c = t.record(.loadStarted, at: base.addingTimeInterval(0.002))
        let d = t.record(.loadFinished, at: base.addingTimeInterval(0.150))
        let e = t.record(.scrollApplied, at: base.addingTimeInterval(0.170))
        let f = t.record(.engineShown, at: base.addingTimeInterval(0.180))

        #expect(a && b && c && d && e && f)
        #expect(t.orderingProblems.isEmpty)
        #expect(t.isTerminal)
        #expect(abs((t.millisecondsToInteractive ?? 0) - 150) < 0.001)
        #expect(abs((t.snapshotLead ?? -1) - 0.001) < 0.0001)
    }

    @Test("引擎比 snapshot 早出現：snapshotLead 是負數")
    func engineBeforeSnapshot() {
        // 這正是「使用者見到白畫面」的那個形狀：引擎先換上去，圖後到。
        var t = trace()
        let base = t.startedAt
        let a = t.record(.engineCreated, at: base)
        let b = t.record(.snapshotShown, at: base.addingTimeInterval(0.05))
        let c = t.record(.loadStarted, at: base.addingTimeInterval(0.06))
        let d = t.record(.loadFinished, at: base.addingTimeInterval(0.2))

        #expect(a && b && c && d)
        #expect(t.orderingProblems.isEmpty)   // 兩者之間沒有硬性前置
        #expect((t.snapshotLead ?? 1) < 0)    // 但先後是錯的
    }

    @Test("沒有載入完成就換上引擎：可互動時間沒有值")
    func engineShownWithoutLoad() {
        var t = trace()
        let base = t.startedAt
        let a = t.record(.snapshotShown, at: base)
        let b = t.record(.engineCreated, at: base)
        let c = t.record(.engineShown, at: base.addingTimeInterval(0.05))

        #expect(a && b && c)
        #expect(t.orderingProblems.isEmpty)   // engineShown 只需要 engineCreated
        // 「可互動」沒有值 —— 那正是異常：使用者見到引擎，而頁面沒有載入完。
        #expect(t.millisecondsToInteractive == nil)
    }

    @Test("捲動套用之前必須有載入完成")
    func scrollBeforeLoad() {
        var t = trace()
        let base = t.startedAt
        let a = t.record(.snapshotShown, at: base)
        let b = t.record(.engineCreated, at: base)
        let c = t.record(.scrollApplied, at: base.addingTimeInterval(0.03))

        #expect(a && b && c)
        #expect(t.orderingProblems.contains("scrollApplied 之前沒有 loadFinished"))
    }

    @Test("重複的事件只收第一次")
    func duplicatesAreDropped() {
        var t = trace()
        let base = t.startedAt
        let a = t.record(.engineCreated, at: base)
        // 重導向會令 `didFinishLoading` 來兩次；第二次不可以把時間推後。
        let b = t.record(.loadFinished, at: base.addingTimeInterval(0.1))
        let again = t.record(.loadFinished, at: base.addingTimeInterval(0.9))

        #expect(a && b)
        #expect(!again)
        #expect(t.eventNames == ["engineCreated", "loadFinished"])
        #expect(abs((t.millisecondsToInteractive ?? 0) - 100) < 0.001)
    }

    @Test("終結之後遲到的事件被丟掉")
    func lateEventsAreDropped() {
        var t = trace()
        let base = t.startedAt
        let a = t.record(.snapshotShown, at: base)
        let b = t.record(.engineCreated, at: base)
        let c = t.record(.abandoned, at: base.addingTimeInterval(5), note: "5 秒內沒有載入完成")

        // 這是 C3 的教訓：看門狗放手之後遲到的回報，若仍然寫進紀錄，
        // 一個「放棄了」的還原會看起來像成功。
        let d = t.record(.loadFinished, at: base.addingTimeInterval(5.1))
        let e = t.record(.engineShown, at: base.addingTimeInterval(5.2))

        #expect(a && b && c)
        #expect(!d)
        #expect(!e)
        #expect(t.eventNames == ["snapshotShown", "engineCreated", "abandoned"])
        #expect(t.millisecondsToInteractive == nil)
    }

    @Test("放棄之後仍然算終結")
    func abandonedIsTerminal() {
        var t = trace()
        let a = t.record(.abandoned, at: t.startedAt, note: "載入失敗")
        #expect(a)
        #expect(t.isTerminal)
    }

    @Test("捲動的判準要看讀回的值")
    func scrollRestoredNeedsActual() {
        var t = trace()
        t.noteScroll(target: 3000, actual: nil)
        #expect(!t.scrollRestored)   // 設定成功但讀不到 ≠ 還原成功

        t.noteScroll(target: 3000, actual: 3001)
        #expect(t.scrollRestored)

        t.noteScroll(target: 3000, actual: 12)
        #expect(!t.scrollRestored)   // 被頁面高度夾住：看起來「有捲」，其實錯了
    }

    @Test("沒有 snapshot 那一幀時，可互動時間仍然算得出來")
    func interactiveTimeWithoutSnapshot() {
        var t = trace()
        let a = t.record(.engineCreated, at: t.startedAt.addingTimeInterval(0.05))
        let b = t.record(.loadFinished, at: t.startedAt.addingTimeInterval(0.25))
        #expect(a && b)
        #expect(abs((t.millisecondsToInteractive ?? 0) - 250) < 0.001)
    }
}
