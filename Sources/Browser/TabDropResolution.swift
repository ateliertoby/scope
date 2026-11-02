import Foundation

/// 拖放的索引換算。
///
/// 拖放有兩個不同的「索引」概念，混在一起就會出 off-by-one：
///  - **插入位置**（insertion index）：游標在 tabs 之間的位置，範圍 `0...count`
///    （可以放在最後一個之後，所以是 count 而不是 count-1）。
///  - **移動目標**（destination）：`TabStore.move(from:to:)` 的第二個參數，
///    語義是「先移除來源，再插入到移除後陣列的索引」，範圍 `0...count-1`。
///
/// 兩者差 1，而且方向不對就會差 2。所以這段邏輯抽出來、寫成純函數、用測試鎖死，
/// 不留在 UI 層靠手感驗證。
public enum TabDropResolution {

    /// 把插入位置換算成 `TabStore.move(from:to:)` 的目標索引。
    /// 回傳 `nil` 代表不需要移動（放回原位、或索引無效）。
    public static func destinationIndex(insertionIndex: Int, from: Int, count: Int) -> Int? {
        guard count > 0, from >= 0, from < count else { return nil }

        let insertion = min(max(insertionIndex, 0), count)
        // 插在來源之後時，移除會令目標左移一格。
        var destination = insertion > from ? insertion - 1 : insertion
        destination = min(max(destination, 0), count - 1)

        return destination == from ? nil : destination
    }

    /// 由游標 x 座標算出插入位置。
    /// - Parameter boundaries: 每個 tab 的 x 中線（已排序、長度 = tab 數）
    public static func insertionIndex(cursorX: CGFloat, boundaries: [CGFloat]) -> Int {
        for (index, midX) in boundaries.enumerated() where cursorX < midX {
            return index
        }
        return boundaries.count
    }
}
