import Foundation

/// 一筆瀏覽歷史（`history` 表的一行）。
///
/// 以 `url` 為唯一鍵：同一個網址再訪只會 `visitCount += 1` 並更新
/// `lastVisited`，不會多出一行 —— 補全清單要的是「去過哪裡」，不是流水帳。
public struct HistoryEntry: Sendable, Equatable {
    public var url: String
    public var title: String
    public var visitCount: Int
    /// Unix epoch 秒。
    public var lastVisited: TimeInterval

    public init(url: String, title: String, visitCount: Int, lastVisited: TimeInterval) {
        self.url = url
        self.title = title
        self.visitCount = visitCount
        self.lastVisited = lastVisited
    }
}
