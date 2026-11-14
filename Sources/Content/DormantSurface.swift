import AppKit

/// 「沒有引擎的分頁」的共同標記。
///
/// 目前有兩個實作：`HibernatedSurface`（純文字卡片）與 `SnapshotSurface`
/// （有圖的卡片）。殼層需要分辨「這個分頁現在有沒有 renderer」，而它唯一的
/// 判斷依據就是 surface 的種類。
///
/// **為甚麼要一個 protocol 而不是直接 `is HibernatedSurface`**：C3 之後會有兩個，
/// C4 之後可能再多一個（顯示中的 snapshot）。每一個 `is` 檢查都是一個會漏的
/// 地方 —— 漏掉的症狀是「這個分頁被當成活的」，於是它永遠不再被休眠、也被算進
/// 「幾個真引擎」的統計裡。用 protocol 之後，新增一種只需要它自己宣告。
@MainActor
public protocol DormantSurface: AnyObject, ContentSurface {
    /// 休眠時記下的狀態。`nil` 代表「冇狀態」（例如啟動時由會話恢復、
    /// 從未真正休眠過的分頁）。
    var hibernatedState: HibernatedState? { get }
}
