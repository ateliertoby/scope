import AppKit
import Browser

/// 服務（Services）的 pasteboard 內容，整理成候選網址。
/// **拿到型別正確的網址就不再讀純文字**：有些 app 會同時放網址與標題，標題不可以變成第二條網址。
struct ServiceInput: Equatable {

    /// 未過濾，交給 `ServiceURLs.extract`。
    let lines: [String]

    /// pasteboard 上實際有的型別，給錯誤訊息用。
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

    /// 給錯誤訊息用。
    var summary: String {
        let kind = types.isEmpty ? "（沒有型別）" : types.joined(separator: ",")
        let content = lines.joined(separator: " / ")
        let clipped = content.count > 80 ? String(content.prefix(80)) + "…" : content
        return "型別=[\(kind)] 內容=\(clipped.isEmpty ? "（空）" : clipped)"
    }
}
