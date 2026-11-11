import Foundation

/// 一個分頁的「活動時間」。
///
/// **時鐘是參數，不是物件。** 沒有全域 `Date()`、沒有 `Clock` 單例：每個查詢都
/// 要求呼叫者傳入 `now`。這樣「15 分鐘」在測試裡是「把 `now` 撥快 15 分」，
/// 不是「等 15 分鐘」；也不會出現「上一個測試把時鐘撥快了，下一個測試繼承了它」
/// 這種只有偶爾紅的失敗。
///
/// 兩個時間戳的分工：
///
/// - `lastForegroundAt`：最後一次**在前台**（切過去、或者從前台切走的那一刻）。
/// - `lastInteractionAt`：最後一次有鍵盤／滑鼠／滾輪落在這個分頁上。
///
/// 為甚麼要兩個：休眠的條件是「沒有人在用」，而「在前台」與「有在用」不是同一件
/// 事 —— 使用者可能把一個分頁切到前景然後去泡咖啡，也可能在切走之前的 0.5 秒
/// 還在打字。取 `max` 是保守的：任何一種活動都令計時重新開始。
///
/// 為甚麼不只用 `lastInteractionAt`：切到前景之後純閱讀（不點、不滾）也應該算
/// 「在用」，而那種情況沒有互動事件。
public struct TabActivity: Sendable, Equatable {

    public private(set) var lastForegroundAt: Date
    public private(set) var lastInteractionAt: Date

    /// 新分頁。`now` 當作「剛剛在前台」—— 保守的起點：一個用 ⌘-click 在背景
    /// 開出來、之後完全沒碰過的分頁，也要等滿門檻才休眠，而不是立刻。
    public init(at now: Date) {
        self.lastForegroundAt = now
        self.lastInteractionAt = now
    }

    /// 這個分頁現在在前台（剛切過去），或者剛剛切走。兩種情況都是「此刻在前台」。
    public mutating func noteForeground(at now: Date) {
        lastForegroundAt = now
    }

    public mutating func noteInteraction(at now: Date) {
        lastInteractionAt = now
    }

    /// 最後一次「有在用」的時刻。
    public var activeSince: Date {
        max(lastForegroundAt, lastInteractionAt)
    }

    /// 距離最後一次「有在用」多少秒。
    ///
    /// **可能回負數**：系統時鐘被 NTP 往回跳、或者時間戳來自上一次執行期。
    /// 這裡不 clamp —— 那是決策層的事（`HibernationPolicy.decide` 會把負數當 0，
    /// 於是「時鐘跳回去」＝「不夠久」而不是「很久沒動」）。在這裡靜靜改成 0，
    /// 就會令「時鐘跳了」這個事實從 log 上消失。
    public func idleDuration(now: Date) -> TimeInterval {
        now.timeIntervalSince(activeSince)
    }
}
