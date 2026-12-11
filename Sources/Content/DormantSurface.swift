import AppKit

/// 沒有引擎的分頁的共同標記（`HibernatedSurface`、`SnapshotSurface`）。
/// 殼層用它判斷分頁有沒有 renderer，不要逐個檢查具體型別。
@MainActor
public protocol DormantSurface: AnyObject, ContentSurface {
    /// `nil` 代表從未真正休眠過（例如由會話恢復的分頁）。
    var hibernatedState: HibernatedState? { get }
}
