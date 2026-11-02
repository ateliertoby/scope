import Browser
import Observation

/// 命令面板的狀態。
///
/// 按鍵處理放在 `PalettePanel.sendEvent`（AppKit），不放 SwiftUI 的 `onKeyPress`：
/// SwiftUI 的 TextField 由 NSTextField 支撐，方向鍵會被 field editor 吃掉，
/// 在 SwiftUI 層攔不一定收到。AppKit 層攔是確定的。
/// 所以這裡只存狀態，不處理事件。
@Observable
@MainActor
final class PaletteModel {

    private(set) var items: [CommandItem] = []

    /// 查詢可以當網址時，插在清單最前面的那條「前往 …」。
    ///
    /// 用閉包而不是在這裡 import `PaletteUrlCommand`：模型不應該知道
    /// 「網址」是什麼，它只管清單怎麼排。測試也就可以塞一條假的進來。
    var urlCommand: ((String) -> CommandItem?)?

    var query: String = "" {
        didSet {
            if query != oldValue { selection = 0 }
        }
    }

    var selection: Int = 0

    /// 只經過搜尋過濾、不含網址候選。保留它是為了讓過濾邏輯能被單獨斷言。
    var filtered: [CommandItem] {
        PaletteFilter.filter(items.map(\.candidate), query: query).map { items[$0] }
    }

    /// 畫面實際顯示、鍵盤實際可選的清單：網址候選（如有）+ 過濾結果。
    ///
    /// 選取、上下移動、Enter 全部以這一份為準 —— 若用 `filtered` 而畫面用
    /// 這一份，就會出現「游標指著 A，Enter 執行 B」。這種錯位不會報錯，
    /// 只會偶爾執行錯命令。
    var visibleItems: [CommandItem] {
        var list = filtered
        if let leading = urlCommand?(query) {
            list.insert(leading, at: 0)
        }
        return list
    }

    var selectedItem: CommandItem? {
        let list = visibleItems
        guard list.indices.contains(selection) else { return list.first }
        return list[selection]
    }

    func load(_ newItems: [CommandItem]) {
        items = newItems
        query = ""
        selection = 0
    }

    /// 上下移動並繞回。清單為空時留在 0。
    func moveSelection(by delta: Int) {
        let count = visibleItems.count
        guard count > 0 else {
            selection = 0
            return
        }
        selection = ((selection + delta) % count + count) % count
    }
}
