import Foundation

/// 一次休眠留下的全部狀態。不可變：要更新就換一個新的值。
/// 放在 Content 是因為 `DormantSurface` 要用，而依賴方向是 Browser → Content。
public struct HibernatedState: Sendable, Equatable {

    public let url: URL
    public let title: String

    /// 主 frame 的 `window.scrollY`（CSS px）。取不到時是 nil，不是 0。
    public let scrollY: Double?

    /// snapshot 檔名，不是絕對路徑。nil 代表沒有圖，是合法狀態。
    public let snapshotName: String?

    public let hibernatedAt: Date

    /// 休眠原因，給 log 與 tooltip。例如 `"背景 15.2 分鐘"`。
    public let reason: String

    public init(url: URL,
                title: String,
                scrollY: Double? = nil,
                snapshotName: String? = nil,
                hibernatedAt: Date,
                reason: String) {
        self.url = url
        self.title = title
        self.scrollY = scrollY
        self.snapshotName = snapshotName
        self.hibernatedAt = hibernatedAt
        self.reason = reason
    }

    /// snapshot 寫檔是非同步的，狀態可能在寫完之前就建立了。
    public func withSnapshot(_ name: String?) -> HibernatedState {
        HibernatedState(url: url, title: title, scrollY: scrollY,
                        snapshotName: name, hibernatedAt: hibernatedAt, reason: reason)
    }

    public func age(now: Date) -> TimeInterval {
        now.timeIntervalSince(hibernatedAt)
    }
}
