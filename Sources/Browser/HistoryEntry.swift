import Foundation

/// 一筆瀏覽歷史，以 `url` 為唯一鍵：再訪只更新 `visitCount` 與 `lastVisited`。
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
