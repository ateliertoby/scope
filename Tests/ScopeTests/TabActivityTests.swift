import Foundation
import Testing

import Browser

/// M3 C1：每個分頁的活動時間。
///
/// 時鐘是**參數**，所以這裡的時間全部是算術：`base.addingTimeInterval(900)`。
/// 沒有 `sleep`、沒有 `Date()`、沒有需要重設的全域狀態。
@Suite("分頁活動時間（可注入的時鐘）")
struct TabActivityTests {

    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("新分頁：idle = 0")
    func freshTabIsIdleZero() {
        let activity = TabActivity(at: base)
        #expect(activity.idleDuration(now: base) == 0)
        #expect(activity.activeSince == base)
    }

    @Test("在前台放了 15 分鐘：idle = 900")
    func idleGrows() {
        var activity = TabActivity(at: base)
        activity.noteForeground(at: base)
        #expect(activity.idleDuration(now: base.addingTimeInterval(900)) == 900)
    }

    @Test("切走之後才開始計時（切走那一刻算「在前台」）")
    func leavingForegroundRestartsClock() {
        var activity = TabActivity(at: base)
        // 在前台待了 5 分鐘，然後切走。
        let leftAt = base.addingTimeInterval(300)
        activity.noteForeground(at: leftAt)
        // 切走後 60 秒 → idle 是 60，不是 360。
        #expect(activity.idleDuration(now: leftAt.addingTimeInterval(60)) == 60)
    }

    @Test("互動也算活動：滾動一下會令計時重新開始")
    func interactionRestartsClock() {
        var activity = TabActivity(at: base)
        let scrolledAt = base.addingTimeInterval(600)
        activity.noteInteraction(at: scrolledAt)
        #expect(activity.idleDuration(now: scrolledAt.addingTimeInterval(30)) == 30)
    }

    @Test("較早的互動不會蓋掉較新的前台時間（取 max）")
    func interactionOlderThanForegroundIsIgnored() {
        var activity = TabActivity(at: base)
        // 互動發生在前台之後的時刻之前 —— 時序上不可能，但資料會這樣來
        // （例如從會話還原）。取 max 就不會倒退。
        activity.noteInteraction(at: base.addingTimeInterval(10))
        activity.noteForeground(at: base.addingTimeInterval(500))
        #expect(activity.activeSince == base.addingTimeInterval(500))
        #expect(activity.idleDuration(now: base.addingTimeInterval(560)) == 60)
    }

    @Test("時鐘被跳回去：idle 是負數，而且不在這裡被抹平")
    func clockGoingBackwards() {
        var activity = TabActivity(at: base)
        activity.noteForeground(at: base)
        // 系統時鐘往回跳 5 分鐘。
        let earlier = base.addingTimeInterval(-300)
        #expect(activity.idleDuration(now: earlier) == -300)
        // 抹平的話，「時鐘跳了」這件事會從 log 上消失，而它的後果
        // （這個分頁永遠不休眠，或者一休眠就錯）就沒有人看得出來。
    }

    @Test("由上一次執行期還原：idle 可以很大")
    func restoredFromLastRun() {
        let activity = TabActivity(at: .distantPast)
        #expect(activity.idleDuration(now: base) > 1e8)
    }
}
