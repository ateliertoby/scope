import Foundation

/// 別的 app 透過「服務」選單交給我們的文字 → 要開啟的網址。
///
/// 這一層是純值運算：不需要 `NSPasteboard`、不需要視窗，所以「貼一段垃圾會怎樣」
/// 可以在單元測試裡跑，不必真的去 TextEdit 選字。
///
/// 為甚麼不直接對整段文字做一次 `OmniboxInput.parse`：服務收到的是**使用者的
/// 選取範圍**，可能是一條網址、也可能是五行網址，或者一整段含網址的文章。
/// 逐行判斷才不會把「一段文章」變成一個搜尋頁 —— 使用者按的是「用 Scope 開啟」，
/// 不是「拿這段文字去搜尋」。
public enum ServiceURLs {

    /// 一次最多開幾個分頁。
    ///
    /// 選取一整份網址清單（幾百行）之後按服務，可以在一秒內叫出幾百個
    /// renderer。上限不是防惡意，是防「手滑」——而手滑的人不會知道
    /// 是自己手滑。
    public static let maxURLs = 20

    /// 一行一行看，只留「本身就是網址」的那些。
    ///
    /// - 逐行 `OmniboxInput.parse`：回 `.search` 的一律拒絕
    ///   （`OmniboxInput` 對 `hello world` 會回搜尋，那是網址欄的行為，不是服務的）。
    /// - 白名單與開頁那條路共用（`OpenURLPolicy`）：`javascript:` 由外部送進來
    ///   等於在別人的頁面上執行腳本。
    /// - 去重：同一條網址選到兩次不應該開兩個分頁。
    public static func extract(from lines: [String]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []

        for line in lines {
            if result.count >= maxURLs { break }
            // 一段選取文字裡可能同時有多行（TextEdit 的選取就是以換行分隔）。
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
