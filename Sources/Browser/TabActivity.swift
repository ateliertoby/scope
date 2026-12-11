import Foundation

/// 一個分頁的活動時間。時鐘由呼叫者以 `now` 傳入。
public struct TabActivity: Sendable, Equatable {

    public private(set) var lastForegroundAt: Date
    public private(set) var lastInteractionAt: Date

    /// 新分頁當作剛剛在前台：背景開出來的分頁也要等滿門檻才休眠。
    public init(at now: Date) {
        self.lastForegroundAt = now
        self.lastInteractionAt = now
    }

    /// 切到前台、或者剛從前台切走時呼叫。
    public mutating func noteForeground(at now: Date) {
        lastForegroundAt = now
    }

    public mutating func noteInteraction(at now: Date) {
        lastInteractionAt = now
    }

    /// 兩者取較晚：純閱讀沒有互動事件，但也算在用。
    public var activeSince: Date {
        max(lastForegroundAt, lastInteractionAt)
    }

    /// 距離最後一次「有在用」的秒數。系統時鐘往回跳時**可能是負數**，由 `HibernationPolicy.decide` 當成 0。
    public func idleDuration(now: Date) -> TimeInterval {
        now.timeIntervalSince(activeSince)
    }
}
