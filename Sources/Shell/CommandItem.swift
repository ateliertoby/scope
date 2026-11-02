import AppKit
import Browser

/// 一條可在命令面板執行的命令。
///
/// `keywords` 是給搜尋用的別名（例如「新分頁」要能用 "new" / "tab" 找到）。
@MainActor
struct CommandItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let keywords: [String]
    let perform: () -> Void

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        perform: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.perform = perform
    }

    var candidate: PaletteCandidate {
        PaletteCandidate(title: title, keywords: keywords + (subtitle.map { [$0] } ?? []))
    }
}
