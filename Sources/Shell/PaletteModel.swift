import Browser
import Observation

/// 命令面板的狀態。按鍵在 `PalettePanel.sendEvent` 處理：SwiftUI 的 `onKeyPress` 會被 field editor 搶先。
@Observable
@MainActor
final class PaletteModel {

    private(set) var items: [CommandItem] = []

    /// 查詢可以當網址時，插在清單最前面的「前往 …」。
    var urlCommand: ((String) -> CommandItem?)?

    var query: String = "" {
        didSet {
            if query != oldValue { selection = 0 }
        }
    }

    var selection: Int = 0

    /// 只經過搜尋過濾，不含網址候選。
    var filtered: [CommandItem] {
        PaletteFilter.filter(items.map(\.candidate), query: query).map { items[$0] }
    }

    /// 畫面顯示的清單：網址候選（如有）+ 過濾結果。
    /// 選取、移動、Enter **全部以這一份為準**，否則會「游標指著 A，Enter 執行 B」。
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

    /// 上下移動並繞回。
    func moveSelection(by delta: Int) {
        let count = visibleItems.count
        guard count > 0 else {
            selection = 0
            return
        }
        selection = ((selection + delta) % count + count) % count
    }
}
