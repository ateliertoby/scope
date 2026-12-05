import Foundation

/// 右鍵選單的「情境」：CEF 在 `OnBeforeContextMenu` 交給我們的、關於
/// 「右鍵按在哪裡」的全部事實。
///
/// 刻意是一個不含 CEF 型別的純值：選單該有甚麼項目是一個可以單獨測的決定，
/// 與「CEF 怎樣把 `params` 讀出來」無關。這一條分界線是 C1 的整個設計重點 ——
/// 引擎回呼 → 純函式決定 → 殼層執行。之後每個 checkpoint 都用同一個形狀。
public struct ContextMenuContext: Equatable, Sendable {

    /// 右鍵落在一條連結上時的目標網址。空白處是 nil。
    public var linkURL: URL?

    /// 右鍵落在一張圖片上時圖片的網址（`<img src>`）。不是圖片是 nil。
    ///
    /// 與 `linkURL` 可以同時存在：`<a><img></a>` 是最常見的組合，
    /// 那時 CEF 兩個都會給，選單就該兩組都出。
    public var imageURL: URL?

    public init(linkURL: URL? = nil, imageURL: URL? = nil) {
        self.linkURL = linkURL
        self.imageURL = imageURL
    }
}

/// 我們自己的選單命令。
///
/// rawValue **必須**落在 CEF 的 `MENU_ID_USER_FIRST…MENU_ID_USER_LAST`
/// （26500…28500，見 `vendor/cef/include/internal/cef_types.h`）之內：
/// 超出範圍的 id 會與 Chromium 自己的內部命令撞號，症狀是「按了某個項目，
/// 觸發了完全無關的動作」，而且不報錯。
///
/// 這個範圍假設由 `ScopeBrowserView.mm` 的 `static_assert` 鎖住（編譯期），
/// 並由單元測試 `ContextMenuTests.testCommandsAreInsideCEFUserRange` 再鎖一次
/// （執行期）。兩邊都要，因為 Swift 這邊看不到 CEF 的標頭。
public enum ContextMenuCommand: Int, Sendable, CaseIterable {
    case openLinkInNewTab = 26501
    case copyLinkAddress = 26502
    case openImageInNewTab = 26503
    case copyImageAddress = 26504
    /// 檢查元素（M4 M1）。不需要網址：它作用在「右鍵按下的那一點」。
    case inspectElement = 26505
}

/// 一個選單項目的「決定」（不含 UI）。
public struct ContextMenuItem: Equatable, Sendable {
    public var command: ContextMenuCommand
    public var title: String
    public var enabled: Bool
    /// 放在預設選單的最後（而不是最前）。「檢查元素」在每個瀏覽器都是最後一項，
    /// 放在最前面會令「在新分頁開啟連結」的肌肉記憶失效。
    public var atEnd: Bool

    public init(command: ContextMenuCommand, title: String, enabled: Bool = true,
                atEnd: Bool = false) {
        self.command = command
        self.title = title
        self.enabled = enabled
        self.atEnd = atEnd
    }
}

/// 由情境決定「我們要加哪些項目」。
///
/// 語義（寫死，由 `ContextMenuTests` 鎖住）：
/// - **沒有連結就沒有連結相關的項目**（不是灰掉 —— 面板裡出現灰項目是
///   M1 C4 已經定下的規矩：不出現比出現但按不下去好）。
/// - 連結與圖片各自獨立判斷，`<a><img></a>` 兩組都出，連結在前。
/// - 「檢查元素」永遠在，而且排在預設選單最後（`atEnd`）。
/// - 不提供「另存圖片」：那需要下載路徑（C3），現在給一個按下去會沒反應的
///   項目比不給更差。
public enum ContextMenuBuilder {

    /// 這個命令是否靠網址執行。`inspectElement` 不是。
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

    /// 某個命令要用哪個網址。`nil` = 這個情境不該出現這個命令，
    /// 或者這個命令本來就不需要網址（`requiresURL == false`）。
    ///
    /// 放在這裡而不是在執行的地方，是為了讓「選單顯示甚麼」與
    /// 「按下去做甚麼」用同一份判斷：兩邊各寫一次，就一定會有一天不一致，
    /// 而那種 bug 是「選單有這個項目，但按下去用錯的網址」—— 使用者只會
    /// 覺得「有時對有時不對」，沒有辦法重現。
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
