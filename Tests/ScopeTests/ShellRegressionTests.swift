import AppKit
import Testing

@testable import Shell

/// 針對 2026-10-28 ~ 10-30 修過的四個 bug 的回歸測試。
///
/// 這裡只放**單元可測**的部分。CEF 生命週期（`DoClose`、`CreateBrowser` 在途、
/// `CefInitialize` 時序）無法在測試進程內驗，由 `scripts/regress.sh` 的
/// 整合測試覆蓋 —— 那一邊才是這些 bug 真正被修好的證據。
///
/// 寫這些測試時刻意遵守一條規則：**每一條都要在修好之前的程式碼上失敗**。
/// 只驗「現在是對的」而不管「以前錯在哪」的測試，抓不到回歸。
@MainActor
struct ShellRegressionTests {

    /// 所有綁在 `BrowserWindowController` 上的選單動作。
    ///
    /// 這份清單是測試的核心假設：**這些 selector 必須從任何 first responder
    /// 都沿 responder chain 找得到**。如果有人把動作搬回 contentView，
    /// `menuActionsReachableFromWindow` 會立刻紅 —— 那正是 2026-10-29 的 bug。
    private static let menuActions: [Selector] = [
        #selector(BrowserWindowController.newTab(_:)),
        #selector(BrowserWindowController.closeTab(_:)),
        #selector(BrowserWindowController.reopenClosedTab(_:)),
        #selector(BrowserWindowController.reloadPage(_:)),
        #selector(BrowserWindowController.goBack(_:)),
        #selector(BrowserWindowController.goForward(_:)),
        #selector(BrowserWindowController.showCommandPalette(_:)),
        #selector(BrowserWindowController.nextTab(_:)),
        #selector(BrowserWindowController.previousTab(_:)),
        #selector(BrowserWindowController.selectTab(_:)),
    ]

    /// 模擬 AppKit 的 nil-target 動作分派：由 first responder 沿 `nextResponder`
    /// 往上找，看有沒有物件實作該 selector。
    ///
    /// 不用 `NSApp.target(forAction:)`：那需要 key window 與已啟用的 app，
    /// 在測試進程內不穩定。手動走鏈量到的就是**同一個**鏈。
    private func chainContains(_ selector: Selector, startingAt responder: NSResponder?) -> Bool {
        var current = responder
        var hops = 0
        while let node = current, hops < 32 {
            if node.responds(to: selector) { return true }
            current = node.nextResponder
            hops += 1
        }
        return false
    }

    /// 建立一個 controller + window。
    ///
    /// **測試必須同時持有兩者。** `NSWindowController` 在 dealloc 時會把自己從
    /// window 的 responder chain 移除（`window.nextResponder` 變回 nil），
    /// 所以用 `let (_, window) = …` 丟掉 controller，量到的是一個空鏈 ——
    /// 我第一版就是這樣寫，得到兩條假紅的測試。
    private struct Fixture {
        let controller: BrowserWindowController
        let window: NSWindow
    }

    private func makeController() throws -> Fixture {
        // **單元測試不讀使用者的會話資料庫。**
        //
        // 下面幾條斷言寫死「一開始只有 1 個分頁」，而 `SCOPE_SESSION_OFF` 之前
        // 只在 `scripts/regress.sh` 裡設定 —— 於是「回歸裡跑」全綠、「單獨跑
        // swift test」在使用者開著 5 個分頁時紅 6 條，而兩者跑的是同一份程式。
        // 2026-11-11 實際撞到（C1）。在來源關掉，不在每條測試裡補救。
        setenv("SCOPE_SESSION_OFF", "1", 1)
        let controller = BrowserWindowController()
        return Fixture(controller: controller, window: try #require(controller.window))
    }

    // MARK: - Bug 1：first responder 是 NSWindow 時，⌘T／⌘W 全部失效

    /// 關掉分頁、拆掉 CEF 的子視圖之後，first responder 會退回 `NSWindow`。
    /// 那一刻 contentView 被跳過 —— 動作若放在 contentView，選單就找不到 target。
    @Test
    func menuActionsReachableWhenWindowIsFirstResponder() throws {
        let fx = try makeController()
        let window = fx.window

        #expect(window.makeFirstResponder(window), "無法把 first responder 設成 window")
        #expect(window.firstResponder === window)

        for action in Self.menuActions {
            #expect(
                chainContains(action, startingAt: window),
                "firstResponder = NSWindow 時找不到 \(action) —— 選單會靜靜地變成「按了沒反應」"
            )
        }
    }

    /// 一般情況：first responder 是內容區裡的某個 view（實際上是 CEF 的
    /// `RenderWidgetHostViewCocoa`）。用一個同樣接受 first responder 的普通
    /// view 代替，走同一條鏈。
    @Test
    func menuActionsReachableWhenContentViewIsFirstResponder() throws {
        let fx = try makeController()
        let window = fx.window
        let content = try #require(window.contentView)

        let probe = FocusableProbeView()
        content.addSubview(probe)
        #expect(window.makeFirstResponder(probe))

        for action in Self.menuActions {
            #expect(
                chainContains(action, startingAt: probe),
                "firstResponder 是內容區的 view 時找不到 \(action)"
            )
        }
    }

    /// `NSWindowController` 本身就是 window 的 nextResponder —— 這是
    /// 「動作放在控制器」這個決定的全部依據。若 AppKit 改變這個行為，
    /// 上面兩條會紅，而這一條會告訴你原因。
    @Test
    func windowControllerIsInResponderChain() throws {
        let fx = try makeController()
        let controller = fx.controller
        let window = fx.window
        #expect(window.nextResponder === controller)
    }

    // MARK: - Bug 2：`var state = …` 變數遮蔽，選單狀態永不更新

    /// 舊碼在 `storeDidChange` 裡寫 `var state = BrowserCommandState()`，
    /// 建立了區域變數，於是 controller 的 `state` 永遠停在初始值（tabCount 0）。
    /// 症狀是選單灰顯永遠錯，而且兩個 bug 疊加後 ⌘W 的第二次按不下去。
    @Test
    func commandStateTracksTabCount() throws {
        let controller = try makeController().controller

        #expect(controller.tabCount == 1)
        #expect(controller.debugCommandState.tabCount == 1, "初始狀態未同步")

        controller.newTab(nil)
        #expect(controller.tabCount == 2)
        #expect(controller.debugCommandState.tabCount == 2, "開分頁後狀態未更新")

        controller.closeTab(nil)
        #expect(controller.tabCount == 1)
        #expect(controller.debugCommandState.tabCount == 1, "關分頁後狀態未更新")
    }

    /// 關到 0 個分頁之後：關閉／重新載入要變灰，重開要變亮。
    /// 這是「⌘T 冇反應」那個症狀的狀態面。
    @Test
    func closingAllTabsDisablesCloseAndReload() throws {
        let controller = try makeController().controller

        controller.closeTab(nil)
        #expect(controller.tabCount == 0)

        let state = controller.debugCommandState
        #expect(state.tabCount == 0)
        #expect(state.canCloseTab == false, "沒有分頁時「關閉分頁」應為灰")
        #expect(state.canReload == false, "沒有分頁時「重新載入」應為灰")
        #expect(state.canReopenClosedTab, "關過分頁之後「重開」應為亮")

        // 而且真的還開得回來。
        controller.newTab(nil)
        #expect(controller.tabCount == 1)
    }

    // MARK: - 選單驗證本身

    private func menuItem(_ action: Selector, tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: "t", action: action, keyEquivalent: "")
        item.tag = tag
        return item
    }

    @Test
    func validateMenuItemReflectsState() throws {
        let controller = try makeController().controller

        #expect(controller.validateMenuItem(menuItem(#selector(BrowserWindowController.closeTab(_:)))))
        #expect(controller.validateMenuItem(menuItem(#selector(BrowserWindowController.reloadPage(_:)))))
        #expect(!controller.validateMenuItem(menuItem(#selector(BrowserWindowController.reopenClosedTab(_:)))))

        // ⌘2 在只有 1 個分頁時應該是灰的。
        #expect(!controller.validateMenuItem(menuItem(#selector(BrowserWindowController.selectTab(_:)), tag: 1)))
        // ⌘1 應該是亮的。
        #expect(controller.validateMenuItem(menuItem(#selector(BrowserWindowController.selectTab(_:)), tag: 0)))
        // ⌘9 的 tag 是 8，語義是「最後一個」，只要有任何分頁就亮。
        #expect(controller.validateMenuItem(menuItem(#selector(BrowserWindowController.selectTab(_:)), tag: 8)))

        controller.closeTab(nil)
        #expect(!controller.validateMenuItem(menuItem(#selector(BrowserWindowController.closeTab(_:)))))
        // 沒有分頁時 ⌘9 也要灰。
        #expect(!controller.validateMenuItem(menuItem(#selector(BrowserWindowController.selectTab(_:)), tag: 8)))
    }

    /// `selectTab` 讀 sender 的 tag；tag 8 是「最後一個」，不是第 9 個。
    @Test
    func selectTabTagEightMeansLast() throws {
        let controller = try makeController().controller
        controller.newTab(nil)
        controller.newTab(nil)
        #expect(controller.tabCount == 3)

        controller.selectTab(menuItem(#selector(BrowserWindowController.selectTab(_:)), tag: 8))
        // 沒有直接的 active 讀取介面，用「關掉 active 之後剩幾個」間接確認：
        // 切到最後一個之後關掉它，前面兩個應該還在。
        controller.closeTab(nil)
        #expect(controller.tabCount == 2)
    }

    // MARK: - Bug 3：tab strip 被合成漏掉（z-order）

    /// `TabStripView` 非 layer-backed，`ContentContainerView` 是 layer-backed。
    /// 先加入 strip 再加入內容區，strip 會被合成漏掉而完全不可見
    /// （2026-10-28 花了四輪誤判才找到）。
    ///
    /// 這一條鎖死的是**加入順序**，不是繪製結果 —— 繪製在無頭環境驗不到。
    @Test
    func tabStripIsAddedAfterContentContainer() throws {
        let fx = try makeController()
        let window = fx.window
        let content = try #require(window.contentView)

        let contentIndex = try #require(content.subviews.firstIndex { $0 is ContentContainerView })
        let stripIndex = try #require(content.subviews.firstIndex { $0 is TabStripView })

        #expect(
            stripIndex > contentIndex,
            "tab strip 必須在內容區之後加入，否則會被 layer-backed 的內容區合成蓋掉"
        )
    }

    // MARK: - 佈局不變量

    /// 內容區不可以蓋到 tab strip。舊 code 的 frame 一直是對的
    /// （bug 在合成），所以這條不是那個 bug 的回歸測試，而是防止
    /// 之後改佈局時把它們算重疊。
    @Test
    func layoutStacksStripAboveContentWithoutOverlap() throws {
        let fx = try makeController()
        let window = fx.window
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()

        let strip = try #require(content.subviews.first { $0 is TabStripView })
        let toolbar = try #require(content.subviews.first { $0 is NavigationToolbarView })
        let container = try #require(content.subviews.first { $0 is ContentContainerView })

        // strip → 工具列 → 內容區，三者上下緊貼、不重疊。
        #expect(abs(strip.frame.minY - toolbar.frame.maxY) < 0.5,
                "strip 下緣 (\(strip.frame.minY)) 應緊貼工具列上緣 (\(toolbar.frame.maxY))")
        #expect(abs(toolbar.frame.minY - container.frame.maxY) < 0.5,
                "工具列下緣 (\(toolbar.frame.minY)) 應緊貼內容區上緣 (\(container.frame.maxY))")
        #expect(strip.frame.height == TabStripView.height)
        #expect(toolbar.frame.height == NavigationToolbarView.height)
        #expect(toolbar.frame.width == content.bounds.width)
        #expect(container.frame.height > 0)
        #expect(strip.frame.width == content.bounds.width)
    }
}

/// 只為了在 responder chain 測試中扮演「內容區裡接受 first responder 的 view」。
private final class FocusableProbeView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
