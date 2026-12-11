import Foundation

/// 右鍵選單的情境。不含 CEF 型別，令選單的決定可以單獨測試。
public struct ContextMenuContext: Equatable, Sendable {

    /// 右鍵落在連結上時的目標網址。
    public var linkURL: URL?

    /// 右鍵落在圖片上時的圖片網址。可以與 `linkURL` 同時存在（`<a><img></a>`）。
    public var imageURL: URL?

    public init(linkURL: URL? = nil, imageURL: URL? = nil) {
        self.linkURL = linkURL
        self.imageURL = imageURL
    }
}

/// 自訂的選單命令。rawValue **必須**落在 CEF 的 user 區間 26500…28500，否則會與 Chromium 的內部命令撞號。
/// 由 `ScopeBrowserView.mm` 的 `static_assert` 與 `ContextMenuTests` 鎖住。
public enum ContextMenuCommand: Int, Sendable, CaseIterable {
    case openLinkInNewTab = 26501
    case copyLinkAddress = 26502
    case openImageInNewTab = 26503
    case copyImageAddress = 26504
    /// 作用在右鍵按下的那一點，不需要網址。
    case inspectElement = 26505
}

public struct ContextMenuItem: Equatable, Sendable {
    public var command: ContextMenuCommand
    public var title: String
    public var enabled: Bool
    /// 放在預設選單的最後（而不是最前）。
    public var atEnd: Bool

    public init(command: ContextMenuCommand, title: String, enabled: Bool = true,
                atEnd: Bool = false) {
        self.command = command
        self.title = title
        self.enabled = enabled
        self.atEnd = atEnd
    }
}

/// 由情境決定要加哪些項目。不適用的項目直接不出現，不灰掉。
public enum ContextMenuBuilder {

    public static func requiresURL(_ command: ContextMenuCommand) -> Bool {
        command != .inspectElement
    }

    public static func items(for context: ContextMenuContext) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []

        if context.linkURL != nil {
            items.append(ContextMenuItem(command: .openLinkInNewTab, title: "在新分頁開啟連結"))
            items.append(ContextMenuItem(command: .copyLinkAddress, title: "複製連結網址"))
        }

        if context.imageURL != nil {
            items.append(ContextMenuItem(command: .openImageInNewTab, title: "在新分頁開啟圖片"))
            items.append(ContextMenuItem(command: .copyImageAddress, title: "複製圖片網址"))
        }

        // 任何位置都可以檢查（空白處也是一個元素）。
        items.append(ContextMenuItem(command: .inspectElement, title: "檢查元素", atEnd: true))

        return items
    }

    /// 某個命令要用哪個網址；`nil` = 情境不符，或命令不需要網址。
    /// 顯示與執行必須共用這份判斷，避免兩邊用到不同的網址。
    public static func url(for command: ContextMenuCommand,
                           in context: ContextMenuContext) -> URL? {
        switch command {
        case .openLinkInNewTab, .copyLinkAddress:
            return context.linkURL
        case .openImageInNewTab, .copyImageAddress:
            return context.imageURL
        case .inspectElement:
            return nil
        }
    }
}
