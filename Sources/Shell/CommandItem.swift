import AppKit
import Browser

/// `keywords` 是搜尋用的別名。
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
