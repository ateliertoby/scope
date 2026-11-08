import AppKit
import Browser

/// 服務（Services）交過來的一疊資料，整理成「一行一條候選網址」。
///
/// 為甚麼要有這一層：`NSPasteboard` 的內容**不是**一種形狀。同一個服務宣告
/// 可能收到：
/// - `public.url` → `readObjects` 拿得到 `NSURL`；
/// - `public.utf8-plain-text` → 只有字串（TextEdit 選字就是這個）；
/// - `public.file-url` → Finder 選一個 `.html`。
///
/// 次序有意義：**拿到任何「型別正確的網址」之後就不再讀純文字**。
/// 有些 app 會同時放網址與它的標題（`public.url` + `public.utf8-plain-text`），
/// 兩者都餵進去，一個叫 `example.com` 的標題就會被當成第二條網址，
/// 於是使用者按一次服務開兩個分頁。
struct ServiceInput: Equatable {

    /// 候選字串（未過濾，交給 `ServiceURLs.extract`）。
    let lines: [String]

    /// pasteboard 上實際有哪些型別 —— 出錯時要說得出「我收到了什麼」，
    /// 否則「服務沒反應」永遠沒有下一步可查。
    let types: [String]

    init(lines: [String], types: [String] = []) {
        self.lines = lines
        self.types = types
    }

    init(pasteboard: NSPasteboard) {
        let types = pasteboard.types?.map(\.rawValue) ?? []

        var typed: [String] = []
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: false]
        ) as? [URL] ?? []
        typed.append(contentsOf: objects.map(\.absoluteString))
        if let raw = pasteboard.string(forType: .URL) { typed.append(raw) }
        if let raw = pasteboard.string(forType: .fileURL) { typed.append(raw) }

        if typed.isEmpty, let text = pasteboard.string(forType: .string) {
            typed.append(text)
        }

        self.init(lines: typed, types: types)
    }

    /// 給錯誤訊息用：收到的型別 + 大概內容（截短）。
    var summary: String {
        let kind = types.isEmpty ? "（沒有型別）" : types.joined(separator: ",")
        let content = lines.joined(separator: " / ")
        let clipped = content.count > 80 ? String(content.prefix(80)) + "…" : content
        return "型別=[\(kind)] 內容=\(clipped.isEmpty ? "（空）" : clipped)"
    }
}
