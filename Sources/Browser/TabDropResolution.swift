import Foundation

/// 拖放的索引換算。插入位置的範圍是 `0...count`；`TabStore.move(from:to:)` 的目標是
/// 「移除來源之後」的索引，範圍 `0...count-1`。
public enum TabDropResolution {

    /// 回傳 `nil` 代表不需要移動（放回原位、或索引無效）。
    public static func destinationIndex(insertionIndex: Int, from: Int, count: Int) -> Int? {
        guard count > 0, from >= 0, from < count else { return nil }

        let insertion = min(max(insertionIndex, 0), count)
        // 插在來源之後時，移除會令目標左移一格。
        var destination = insertion > from ? insertion - 1 : insertion
        destination = min(max(destination, 0), count - 1)

        return destination == from ? nil : destination
    }

    /// - Parameter boundaries: 每個 tab 的 x 中線（已排序、長度 = tab 數）
    public static func insertionIndex(cursorX: CGFloat, boundaries: [CGFloat]) -> Int {
        for (index, midX) in boundaries.enumerated() where cursorX < midX {
            return index
        }
        return boundaries.count
    }
}
