import Foundation

/// 歷史補全的排序：純函式，不碰資料庫也不碰 UI。
///
/// 分數 = **匹配品質**（host 開頭 > 網址開頭 > 標題開頭 > 任意子字串）
/// ＋ **frecency**（造訪次數的對數 ＋ 隨時間衰減的新近度）。
///
/// 匹配品質的級距刻意遠大於 frecency 的上限：打 `git` 時，一個只去過一次的
/// `github.com` 必須排在一個去過一百次、但只是標題裡剛好有 "git" 的頁面前面 ——
/// 使用者打的是網址開頭，那個意圖比「常去」更強。frecency 只在**同一級**之內
/// 決定先後。
public enum HistoryRanker {

    /// 只記錄 `http` / `https` 且有 host 的網址。
    ///
    /// `about:`、`file:`、`data:`、`javascript:`、內部頁一律不記：它們不是
    /// 「去過的地方」，放進補全只會令候補清單充滿 `about:blank`。
    public static func shouldRecord(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host, !host.isEmpty else { return false }
        return true
    }

    // MARK: - 分數常數

    /// 各匹配等級的基礎分。級距 1000，frecency 最多約 100 —— 不會跨級。
    enum Match: Int, Comparable {
        case substring = 1000
        case titlePrefix = 2000
        case urlPrefix = 3000
        case hostPrefix = 4000

        static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// 新近度的半衰期：一週。一週前去過的頁面新近度分數剩一半。
    static let recencyHalfLife: TimeInterval = 7 * 24 * 3600

    // MARK: - 排序

    public static func rank(query: String,
                            entries: [HistoryEntry],
                            now: TimeInterval = Date().timeIntervalSince1970,
                            limit: Int = 6) -> [HistoryEntry] {
        guard limit > 0 else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if needle.isEmpty {
            let sorted = entries.sorted { lhs, rhs in
                if lhs.lastVisited != rhs.lastVisited { return lhs.lastVisited > rhs.lastVisited }
                if lhs.visitCount != rhs.visitCount { return lhs.visitCount > rhs.visitCount }
                return lhs.url < rhs.url
            }
            return Array(sorted.prefix(limit))
        }

        var scored: [(entry: HistoryEntry, score: Double)] = []
        scored.reserveCapacity(entries.count)
        for entry in entries {
            guard let match = matchQuality(needle: needle, entry: entry) else { continue }
            let score = Double(match.rawValue) + frecency(entry, now: now)
            scored.append((entry, score))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.lastVisited != rhs.entry.lastVisited {
                return lhs.entry.lastVisited > rhs.entry.lastVisited
            }
            return lhs.entry.url < rhs.entry.url
        }
        return scored.prefix(limit).map(\.entry)
    }

    /// 最好的那一種匹配；完全不匹配回 nil。`needle` 必須已經小寫、去空白。
    static func matchQuality(needle: String, entry: HistoryEntry) -> Match? {
        let url = entry.url.lowercased()
        let host = strippedHost(url)
        let title = entry.title.lowercased()

        if host.hasPrefix(needle) { return .hostPrefix }
        if url.hasPrefix(needle) { return .urlPrefix }
        if title.hasPrefix(needle) { return .titlePrefix }
        if url.contains(needle) || title.contains(needle) { return .substring }
        return nil
    }

    /// 去掉 scheme 與 `www.` 之後的網址（`https://www.github.com/x` → `github.com/x`）。
    ///
    /// 不只是 host：使用者打 `github.com/ap` 也應該算「host 開頭」那一級。
    static func strippedHost(_ lowercasedURL: String) -> String {
        var rest = Substring(lowercasedURL)
        for scheme in ["https://", "http://"] where rest.hasPrefix(scheme) {
            rest = rest.dropFirst(scheme.count)
            break
        }
        if rest.hasPrefix("www.") { rest = rest.dropFirst(4) }
        return String(rest)
    }

    /// 0…~100。造訪次數取對數（第 100 次與第 101 次差不多），新近度按半衰期衰減。
    static func frecency(_ entry: HistoryEntry, now: TimeInterval) -> Double {
        let visits = log2(Double(max(entry.visitCount, 1))) * 8   // 1 次 = 0、1024 次 = 80
        let age = max(now - entry.lastVisited, 0)
        let recency = 20 * pow(0.5, age / recencyHalfLife)        // 剛去過 = 20
        return min(visits, 80) + recency
    }
}
