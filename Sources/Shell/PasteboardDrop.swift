import AppKit
import Browser

/// 由 `NSPasteboard` 讀出 `DroppedPayload`。有些 app 只放 `NSURL`，有些只放字串，所以兩條都試；
/// 先試型別正確的那條，免得把標題文字當成網址。
extension DroppedPayload {

    init(pasteboard: NSPasteboard) {
        var nonFile: URL?
        var file: URL?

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

        // 字串型的退路。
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
