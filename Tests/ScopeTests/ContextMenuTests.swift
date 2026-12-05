import AppKit
import Foundation
import Testing

import Content
@testable import Browser

/// C1：右鍵選單「該有甚麼項目」的純函式。
///
/// 這些斷言守的不是 UI，是**決定**：同一個情境永遠得到同一組項目，
/// 而且「沒有連結就沒有連結項目」。這一條比選單的外觀重要 ——
/// 外觀醜只是不好看，決定錯了是「按下去開錯網址」。
@Suite("右鍵選單決定")
struct ContextMenuTests {

    private let link = URL(string: "https://example.com/a")!
    private let image = URL(string: "https://example.com/p.png")!

    @Test("空白處：只有「檢查元素」，而且排在最後")
    func blankContextHasOnlyInspect() {
        let items = ContextMenuBuilder.items(for: ContextMenuContext())
        #expect(items.map(\.command) == [.inspectElement])
        #expect(items.first?.title == "檢查元素")
        #expect(items.first?.atEnd == true)
    }

    @Test("只有連結：兩個項目，開啟在前，最後是檢查元素")
    func linkOnly() {
        let items = ContextMenuBuilder.items(for: ContextMenuContext(linkURL: link))
        #expect(items.map(\.command) == [.openLinkInNewTab, .copyLinkAddress, .inspectElement])
        #expect(items.allSatisfy { $0.enabled })
    }

    @Test("只有圖片：兩個項目＋檢查元素")
    func imageOnly() {
        let items = ContextMenuBuilder.items(for: ContextMenuContext(imageURL: image))
        #expect(items.map(\.command) == [.openImageInNewTab, .copyImageAddress, .inspectElement])
    }

    /// `<a><img></a>` 是最常見的組合：CEF 兩個都會給，所以兩組都出。
    @Test("連結包圖片：四個項目，連結那組在前，檢查元素最後")
    func linkAndImage() {
        let items = ContextMenuBuilder.items(for: ContextMenuContext(linkURL: link, imageURL: image))
        #expect(items.map(\.command) == [.openLinkInNewTab, .copyLinkAddress,
                                         .openImageInNewTab, .copyImageAddress,
                                         .inspectElement])
    }

    @Test("檢查元素：每個情境都有、id 是 26505、只有它放在最後、不需要網址")
    func inspectElementEverywhere() {
        #expect(ContextMenuCommand.inspectElement.rawValue == 26505)
        let contexts = [
            ContextMenuContext(),
            ContextMenuContext(linkURL: link),
            ContextMenuContext(imageURL: image),
            ContextMenuContext(linkURL: link, imageURL: image),
        ]
        for context in contexts {
            let items = ContextMenuBuilder.items(for: context)
            #expect(items.last?.command == .inspectElement)
            #expect(items.filter(\.atEnd).map(\.command) == [.inspectElement])
        }
        #expect(!ContextMenuBuilder.requiresURL(.inspectElement))
        #expect(ContextMenuBuilder.url(for: .inspectElement,
                                       in: ContextMenuContext(linkURL: link, imageURL: image)) == nil)
    }

    /// 計劃的退出條件原文：「右鍵落在空白處 → 『在新分頁開啟連結』不出現
    /// （不是灰掉）」。所以這裡斷言的是「不存在」，不是「enabled == false」。
    @Test("空白處不會出現連結或圖片的項目（不是灰掉，是不存在）")
    func noLinkItemsOnBlankSpace() {
        let titles = ContextMenuBuilder.items(for: ContextMenuContext()).map(\.title)
        #expect(!titles.contains("在新分頁開啟連結"))
        #expect(!titles.contains("複製圖片網址"))
    }

    /// 命令 id 必須落在 CEF 的 user 區間（26500…28500），否則會與 Chromium
    /// 自己的內部命令撞號 —— 症狀是「按了某個項目，觸發了完全無關的動作」，
    /// 而且不報錯。這個區間在 C++ 那邊由 `static_assert` 鎖，這裡由測試鎖。
    @Test("命令 id 在 CEF 的 user 區間內且不重複")
    func commandsAreInsideCEFUserRange() {
        let values = ContextMenuCommand.allCases.map(\.rawValue)
        #expect(values.allSatisfy { (26500...28500).contains($0) })
        #expect(Set(values).count == values.count)
    }

    /// 「選單顯示甚麼」與「按下去用哪個網址」必須來自同一份判斷。
    /// 分開寫兩次，就一定會有一天不一致，而那種 bug 重現不了。
    @Test("每個命令都有對應的網址；情境沒有就不給")
    func urlMatchesCommand() {
        let both = ContextMenuContext(linkURL: link, imageURL: image)
        #expect(ContextMenuBuilder.url(for: .openLinkInNewTab, in: both) == link)
        #expect(ContextMenuBuilder.url(for: .copyLinkAddress, in: both) == link)
        #expect(ContextMenuBuilder.url(for: .openImageInNewTab, in: both) == image)
        #expect(ContextMenuBuilder.url(for: .copyImageAddress, in: both) == image)

        let blank = ContextMenuContext()
        #expect(ContextMenuBuilder.url(for: .openLinkInNewTab, in: blank) == nil)
        #expect(ContextMenuBuilder.url(for: .copyImageAddress, in: blank) == nil)
    }

    /// 每個顯示出來的命令都必須執行得起來：`items(for:)` 給的項目，
    /// `url(for:in:)` 一定要回一個網址。不然就是「選單有這個項目，
    /// 按下去靜靜地沒有反應」。
    @Test("顯示出來的每個命令都拿得到網址")
    func everyShownItemIsActionable() {
        let contexts = [
            ContextMenuContext(linkURL: link),
            ContextMenuContext(imageURL: image),
            ContextMenuContext(linkURL: link, imageURL: image),
        ]
        for context in contexts {
            for item in ContextMenuBuilder.items(for: context)
            where ContextMenuBuilder.requiresURL(item.command) {
                #expect(ContextMenuBuilder.url(for: item.command, in: context) != nil,
                        "\(item.command) 出現在選單上，但沒有對應網址")
            }
        }
    }
}

// MARK: - 新分頁請求

/// C1：`target="_blank"` / `window.open()` / 右鍵「在新分頁開啟」都走這一條。
///
/// 斷言的重點是「原分頁不動、新分頁在對的位置、背景開不動焦點」——
/// 這三件事任何一件錯了，使用者都會覺得「按了連結，本來那頁不見了」。
@Suite("新分頁請求")
@MainActor
struct NewTabRequestTests {

    private func makeStore() -> TabStore {
        TabStore { FakeSurface(frame: .zero) }
    }

    @Test("前景開：多一個分頁、切成新的、原本那頁原封不動")
    func foregroundOpensAndSelects() {
        let store = makeStore()
        store.newTab(url: URL(string: "https://first.example")!)
        let original = store.tabs[0]
        let target = URL(string: "https://second.example")!

        store.surface(original.surface, requestOpenNewTab: target, foreground: true)

        #expect(store.tabs.count == 2)
        #expect(store.tabs[1].url == target)
        #expect(store.activeID == store.tabs[1].id)
        // 原分頁的網址沒有被改掉 —— 「新分頁」不是「同一頁換網址」。
        #expect(store.tabs[0].url == original.url)
    }

    @Test("背景開：多一個分頁，但焦點留在原本那頁")
    func backgroundDoesNotStealFocus() {
        let store = makeStore()
        store.newTab(url: URL(string: "https://first.example")!)
        let original = store.tabs[0]
        let target = URL(string: "https://background.example")!

        store.surface(original.surface, requestOpenNewTab: target, foreground: false)

        #expect(store.tabs.count == 2)
        #expect(store.activeID == original.id)
    }

    /// 空網址（`window.open()` 之後才 `document.write`）不會變成一個
    /// 「看起來沒反應」的空白分頁。
    ///
    /// 這一條守衛在**引擎那一層**：`URL(string: "")` 是 nil，所以空網址根本
    /// 到不了 store。第一版我在 store 裡寫了一個 `isEmpty` 守衛，測試一跑就
    /// 發現它永遠執行不到（`URL(string: "")!` 在測試裡直接 crash）。
    /// 所以這裡斷言的是那個事實，而不是一個假的守衛。
    @Test("空字串不是合法 URL —— 守衛在引擎那一層，不是 store")
    func emptyStringIsNotAURL() {
        #expect(URL(string: "") == nil)
        // 對照組：同一個建構子對正常網址一定要成功，否則上面的斷言可能
        // 只是「建構子壞了」而不是「空字串不合法」。
        #expect(URL(string: "https://example.com") != nil)
    }
}
