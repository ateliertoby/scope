import Content
import Foundation
import Observation

@Observable
@MainActor
public final class TabModel: Identifiable {

    public let id: UUID
    public var title: String
    public var url: URL
    public var isLoading: Bool
    public let surface: any ContentSurface

    public init(
        id: UUID = UUID(),
        url: URL,
        title: String = "",
        isLoading: Bool = false,
        surface: any ContentSurface
    ) {
        self.id = id
        self.url = url
        self.title = title.isEmpty ? Self.defaultTitle(for: url) : title
        self.isLoading = isLoading
        self.surface = surface
    }

    static func defaultTitle(for url: URL) -> String {
        url.host() ?? url.absoluteString
    }
}
