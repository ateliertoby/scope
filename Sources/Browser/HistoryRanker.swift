import Foundation

/// 歷史補全的排序：匹配品質（host 開頭 > 網址開頭 > 標題開頭 > 子字串）＋ frecency。
/// frecency 只在**同一級**之內決定先後。
public enum HistoryRanker {

    /// 只記錄有 host 的 `http`／`https` 網址。
    public static func shouldRecord(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host, !host.isEmpty else { return false }
        return true
    }

    // MARK: - 分數常數

    /// 級距 1000，frecency 最多 100，不會跨級。
    enum Match: Int, Comparable {
        case substring = 1000
        case titlePrefix = 2000
        case urlPrefix = 3000
        case hostPrefix = 4000

        static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// 一週。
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

    /// 完全不匹配回 nil。`needle` 必須已經小寫、去空白。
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

    /// 去掉 scheme 與 `www.` 的網址，保留路徑（`https://www.github.com/x` → `github.com/x`）。
    static func strippedHost(_ lowercasedURL: String) -> String {
        var rest = Substring(lowercasedURL)
        for scheme in ["https://", "http://"] where rest.hasPrefix(scheme) {
            rest = rest.dropFirst(scheme.count)
            break
        }
        if rest.hasPrefix("www.") { rest = rest.dropFirst(4) }
        return String(rest)
    }

    // MARK: - 行內補全

    /// 行內補全：打 `goo`，輸入框變成 `goo|gle.com`（`|` 之後反白）。
    ///
    /// - 沒打 `/` 也沒打 scheme：只補到 host（含 port），目標是該站的 origin。
    /// - 打了 `/` 或 scheme：照完整網址補，目標是那筆歷史的網址。
    /// - 只看開頭匹配；`topMatches` 應該已由 `rank` 排好，取第一個能補的。
    public static func inlineCompletion(for typed: String,
                                        topMatches: [HistoryEntry]) -> InlineCompletion? {
        // 有空白 = 在打搜尋字，不是網址。
        guard !typed.isEmpty, !typed.contains(where: \.isWhitespace) else { return nil }

        let lower = typed.lowercased()
        let typedScheme = lower.hasPrefix("http://") || lower.hasPrefix("https://")
        let typedWWW = lower.hasPrefix("www.")

        for entry in topMatches {
            if !typedScheme && !typed.contains("/") {
                guard let origin = Origin(entry.url) else { continue }
                let candidate = typedWWW ? origin.hostPort : origin.hostPortWithoutWWW
                // 已經打完整個 host：不要補別的站（`google.com` → `google.com.tw`）。
                if candidate.caseInsensitiveCompare(typed) == .orderedSame { return nil }
                if let suffix = suffix(of: candidate, after: typed) {
                    let target = typedWWW ? origin.url : origin.urlWithoutWWW
                    return InlineCompletion(fullText: typed + suffix, suffix: suffix, targetURL: target)
                }
            } else {
                // 有 scheme 比完整網址（也接受去掉 www 的寫法），沒 scheme 比去掉 scheme 的網址。
                var candidates: [Substring] = []
                if typedScheme {
                    candidates.append(Substring(entry.url))
                    if let scheme = schemePrefix(of: entry.url) {
                        let rest = withoutScheme(entry.url)
                        if hasPrefixCaseInsensitive(rest, "www.") {
                            candidates.append(Substring(scheme + rest.dropFirst(4)))
                        }
                    }
                } else {
                    let rest = withoutScheme(entry.url)
                    candidates.append(typedWWW || !hasPrefixCaseInsensitive(rest, "www.") ? rest : rest.dropFirst(4))
                }
                for candidate in candidates {
                    if let suffix = suffix(of: String(candidate), after: typed) {
                        return InlineCompletion(fullText: typed + suffix, suffix: suffix, targetURL: entry.url)
                    }
                }
            }
        }
        return nil
    }

    /// 剩下的部分，保留原本大小寫。用 `range(of:options:)`：有些字元小寫後長度會變。
    private static func suffix(of candidate: String, after typed: String) -> String? {
        guard let range = candidate.range(of: typed, options: [.anchored, .caseInsensitive]) else {
            return nil
        }
        let rest = candidate[range.upperBound...]
        return rest.isEmpty ? nil : String(rest)
    }

    private static func hasPrefixCaseInsensitive(_ s: Substring, _ prefix: String) -> Bool {
        s.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
    }

    private static func schemePrefix(of url: String) -> String? {
        for scheme in ["https://", "http://"] {
            if let r = url.range(of: scheme, options: [.anchored, .caseInsensitive]) {
                return String(url[..<r.upperBound])
            }
        }
        return nil
    }

    private static func withoutScheme(_ url: String) -> Substring {
        guard let scheme = schemePrefix(of: url) else { return Substring(url) }
        return url.dropFirst(scheme.count)
    }

    private struct Origin {
        let hostPort: String
        let hostPortWithoutWWW: String
        let url: String
        let urlWithoutWWW: String

        init?(_ raw: String) {
            guard let components = URLComponents(string: raw),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  var host = components.host?.lowercased(), !host.isEmpty else { return nil }
            // `URLComponents` 給的 IPv6 host 可能不含方括號。
            if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
            let port = components.port.map { ":\($0)" } ?? ""
            let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            hostPort = host + port
            hostPortWithoutWWW = bare + port
            url = "\(scheme)://\(hostPort)"
            urlWithoutWWW = "\(scheme)://\(hostPortWithoutWWW)"
        }
    }

    /// 0…100：造訪次數取對數，新近度按半衰期衰減。
    static func frecency(_ entry: HistoryEntry, now: TimeInterval) -> Double {
        let visits = log2(Double(max(entry.visitCount, 1))) * 8   // 1 次 = 0、1024 次 = 80
        let age = max(now - entry.lastVisited, 0)
        let recency = 20 * pow(0.5, age / recencyHalfLife)        // 剛去過 = 20
        return min(visits, 80) + recency
    }
}

public struct InlineCompletion: Sendable, Equatable {
    /// `typed + suffix`，保留使用者打的大小寫。
    public let fullText: String
    /// `typed` 之後、要反白的部分。
    public let suffix: String
    /// 按 Enter 要去的網址。
    public let targetURL: String

    public init(fullText: String, suffix: String, targetURL: String) {
        self.fullText = fullText
        self.suffix = suffix
        self.targetURL = targetURL
    }
}
