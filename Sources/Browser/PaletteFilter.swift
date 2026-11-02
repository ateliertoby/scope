import Foundation

/// 命令面板的搜尋候選。
///
/// 與 UI 無關的純資料，令過濾邏輯可以獨立測試 —— 命令面板只有這一段有邏輯，
/// 其餘都是排版與按鍵轉發。
public struct PaletteCandidate: Equatable, Sendable {
    public let title: String
    public let keywords: [String]

    public init(title: String, keywords: [String] = []) {
        self.title = title
        self.keywords = keywords
    }
}

public enum PaletteFilter {

    /// 回傳符合的索引，**已排序**：前綴符合 > 標題包含 > 關鍵字包含。
    ///
    /// 刻意不做模糊比對（subsequence）：命令數量少（幾十條），
    /// 前綴／包含的結果可預測得多，使用者不用猜為什麼某條命令排在前面。
    public static func filter(_ candidates: [PaletteCandidate], query: String) -> [Int] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            return Array(candidates.indices)
        }

        var prefixMatches: [Int] = []
        var titleMatches: [Int] = []
        var keywordMatches: [Int] = []

        for (index, candidate) in candidates.enumerated() {
            let title = candidate.title.lowercased()
            if title.hasPrefix(needle) {
                prefixMatches.append(index)
            } else if title.contains(needle) {
                titleMatches.append(index)
            } else if candidate.keywords.contains(where: { $0.lowercased().contains(needle) }) {
                keywordMatches.append(index)
            }
        }

        return prefixMatches + titleMatches + keywordMatches
    }
}
