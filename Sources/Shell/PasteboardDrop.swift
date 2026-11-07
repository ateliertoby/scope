import AppKit
import Browser

/// 由 `NSPasteboard` 讀出 `DroppedPayload`。
///
/// 為甚麼要有兩條讀法：`public.url` 與 `public.file-url` **不一定**是字串物件。
/// 有些 app 放的是 `NSURL` 本身，`string(forType:)` 會回 nil；反過來，有些
/// （尤其舊 app）只放一個字串但沒有正確的型別。兩條都試，次序是
/// 「先 `readObjects`（型別正確的那條）」，因為它不會把一個看起來像網址的
/// 標題文字當成網址。
extension DroppedPayload {

    init(pasteboard: NSPasteboard) {
        var nonFile: URL?
        var file: URL?

        // 1. 型別正確的那條路。
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: false]
        ) as? [URL] ?? []
        for url in objects {
            if url.isFileURL {
                if file == nil { file = url }
            } else if nonFile == nil {
                nonFile = url
            }
        }

        // 2. 字串型的退路（只在上面完全讀不到時才用）。
        if nonFile == nil, let raw = pasteboard.string(forType: .URL), let url = URL(string: raw) {
            if url.isFileURL { if file == nil { file = url } } else { nonFile = url }
        }
        if file == nil, let raw = pasteboard.string(forType: .fileURL), let url = URL(string: raw) {
            file = url
        }

        self.init(url: nonFile,
                  fileURL: file,
                  text: pasteboard.string(forType: .string))
    }
}
