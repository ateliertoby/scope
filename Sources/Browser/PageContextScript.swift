import Foundation

/// 由頁面讀出來的語境（M4 M2，`GET /active`）。
public struct ExtractedPageContext: Sendable, Equatable, Codable {
    public let selection: String
    public let scrollY: Int
    public let scrollHeight: Int
    public let viewportHeight: Int
    public let text: String
    /// `text` 被截短了（頁面正文超過 `PageContextScript.maxTextLength`）。
    public let truncated: Bool

    public init(selection: String, scrollY: Int, scrollHeight: Int,
                viewportHeight: Int, text: String, truncated: Bool) {
        self.selection = selection
        self.scrollY = scrollY
        self.scrollHeight = scrollHeight
        self.viewportHeight = viewportHeight
        self.text = text
        self.truncated = truncated
    }
}

/// 讀取頁面語境的 JS 與它的回程解析。
///
/// JS 放在 `Browser`（純邏輯層）而不是 Shell：腳本本身是**資料**，它與解析
/// 是一對 —— 改了欄位名而只改一邊，症狀是「Agent 永遠讀到空字串」，
/// 而且不會報錯。放在一起，測試可以同時看著兩邊。
public enum PageContextScript {

    public static let maxSelectionLength = 8_000
    public static let maxTextLength = 32_000

    /// 一個**表達式**（不是語句）：`probeJavaScript` 會把它包進
    /// `String(<expr>)`，所以必須是一個會回傳 JSON 字串的 IIFE。
    ///
    /// 不讀任何表單值、cookie、storage —— 只有使用者在畫面上看得到的文字。
    public static let extractExpression: String = """
    (function(){\
    var sel="";try{sel=((window.getSelection&&window.getSelection())||"").toString()||"";}catch(e){}\
    sel=sel.trim();if(sel.length>\(maxSelectionLength)){sel=sel.slice(0,\(maxSelectionLength));}\
    var de=document.documentElement;\
    var raw=((document.body&&document.body.innerText)||"").replace(/\\n{3,}/g,"\\n\\n").trim();\
    var cut=raw.length>\(maxTextLength);\
    return JSON.stringify({\
    selection:sel,\
    scrollY:Math.round(window.scrollY||0),\
    scrollHeight:Math.round((de&&de.scrollHeight)||0),\
    viewportHeight:Math.round(window.innerHeight||0),\
    text:cut?raw.slice(0,\(maxTextLength)):raw,\
    truncated:cut\
    });\
    })()
    """

    /// 把回程字串解析成語境。任何不對（nil、空、不是 JSON、欄位缺）都回 nil
    /// —— 呼叫者把 nil 當成「讀不到」（`jsAvailable: false`），而不是空白頁。
    ///
    /// 長度上限在這裡**再夾一次**：頁面可以改寫 `JSON.stringify` 或
    /// `String.prototype.slice`，腳本自己的上限不可信。
    public static func parse(_ raw: String?) -> ExtractedPageContext? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        guard let text = object["text"] as? String else { return nil }
        let selection = object["selection"] as? String ?? ""

        func int(_ key: String) -> Int {
            guard let number = object[key] as? NSNumber else { return 0 }
            let value = number.doubleValue
            guard value.isFinite else { return 0 }
            return Int(max(0, min(value, Double(Int32.max))))
        }

        let textTooLong = text.count > maxTextLength
        return ExtractedPageContext(
            selection: selection.count > maxSelectionLength
                ? String(selection.prefix(maxSelectionLength)) : selection,
            scrollY: int("scrollY"),
            scrollHeight: int("scrollHeight"),
            viewportHeight: int("viewportHeight"),
            text: textTooLong ? String(text.prefix(maxTextLength)) : text,
            truncated: (object["truncated"] as? Bool ?? false) || textTooLong
        )
    }
}
