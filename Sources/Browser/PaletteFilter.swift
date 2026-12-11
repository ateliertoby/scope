import Foundation

public struct PaletteCandidate: Equatable, Sendable {
    public let title: String
    public let keywords: [String]

    public init(title: String, keywords: [String] = []) {
        self.title = title
        self.keywords = keywords
    }
}

public enum PaletteFilter {

    /// 回傳符合的索引，已排序：前綴符合 > 標題包含 > 關鍵字包含。不做模糊比對。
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
