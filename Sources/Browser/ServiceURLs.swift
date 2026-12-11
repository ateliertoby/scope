import Foundation

/// 別的 app 透過「服務」選單交來的文字 → 要開啟的網址。
public enum ServiceURLs {

    /// 一次最多開幾個分頁，避免誤選一大份清單時叫出幾百個 renderer。
    public static let maxURLs = 20

    /// 逐行只留本身就是網址的（`.search` 一律拒絕），過 `OpenURLPolicy` 白名單並去重。
    public static func extract(from lines: [String]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []

        for line in lines {
            if result.count >= maxURLs { break }
            // 一個項目裡可能有多行。
            for piece in line.split(whereSeparator: { $0.isNewline }) {
                let trimmed = piece.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty,
                      case .url(let parsed)? = OmniboxInput.parse(trimmed),
                      OpenURLPolicy.accepts(parsed),
                      seen.insert(parsed.absoluteString).inserted
                else { continue }
                result.append(parsed)
                if result.count >= maxURLs { break }
            }
        }
        return result
    }
}
