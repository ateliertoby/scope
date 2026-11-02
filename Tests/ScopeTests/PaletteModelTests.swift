import AppKit
import Testing

import Browser
@testable import Shell

/// `PaletteModel` 的顯示清單。
///
/// 這裡鎖的是一個不會報錯的 bug：畫面用一份清單、選取／Enter 用另一份。
/// 症狀是「游標指著 A，按 Enter 執行了 B」—— 沒有 crash、沒有 log，
/// 只有偶爾做錯事。
@MainActor
@Suite("命令面板的清單")
struct PaletteModelTests {

    private func item(_ id: String, _ title: String, _ keywords: [String] = []) -> CommandItem {
        CommandItem(id: id, title: title, keywords: keywords, perform: {})
    }

    private func makeModel() -> PaletteModel {
        let model = PaletteModel()
        // 關鍵字要照真實命令帶上：`reload` 打的是關鍵字，不是中文標題。
        model.load([item("new-tab", "新分頁", ["new", "tab"]),
                    item("reload", "重新載入", ["reload"])])
        model.urlCommand = { query in
            PaletteUrlCommand.target(for: query).map { target in
                CommandItem(id: "goto-url", title: target.title,
                            subtitle: target.subtitle, perform: {})
            }
        }
        return model
    }

    @Test("空查詢：全部命令，沒有網址候選")
    func emptyQuery() {
        let model = makeModel()
        #expect(model.visibleItems.map(\.id) == ["new-tab", "reload"])
    }

    @Test("打網址：候選排第一，而且是唯一的出路")
    func urlLeadsTheList() {
        let model = makeModel()
        model.query = "example.com"
        #expect(model.visibleItems.map(\.id) == ["goto-url"])
        // 清單只有一條時 Enter 仍然有目標 —— 舊的 `filtered` 是空的，
        // 這一條會是 nil，使用者按 Enter 完全沒反應。
        #expect(model.selectedItem?.id == "goto-url")
        #expect(model.selectedItem?.subtitle == "https://example.com")
    }

    @Test("命令字不會多出一條網址候選")
    func commandWordHasNoURLCandidate() {
        let model = makeModel()
        model.query = "reload"
        #expect(model.visibleItems.map(\.id) == ["reload"])
        #expect(model.selectedItem?.id == "reload")
    }

    @Test("選取只在顯示清單內移動")
    func selectionFollowsVisibleItems() {
        let model = makeModel()
        model.query = "example.com"
        model.moveSelection(by: 1)
        // 只有一條 → 繞回自己，不會變成越界索引
        #expect(model.selection == 0)
        #expect(model.selectedItem?.id == "goto-url")

        model.query = ""
        model.moveSelection(by: 1)
        #expect(model.selectedItem?.id == "reload")
        model.moveSelection(by: 1)
        #expect(model.selectedItem?.id == "new-tab")
    }

    @Test("換查詢會把選取歸零")
    func queryResetsSelection() {
        let model = makeModel()
        model.moveSelection(by: 1)
        #expect(model.selection == 1)
        model.query = "新"
        #expect(model.selection == 0)
        #expect(model.selectedItem?.id == "new-tab")
    }
}
