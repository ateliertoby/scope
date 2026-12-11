import AppKit

/// 選單列，全部程式化建立。
///
/// 1. **快捷鍵由選單項目承載**（`keyEquivalent`），不另設鍵盤處理。
/// 2. **項目一律 nil target**，沿 responder chain 找 `BrowserWindowController`。不用 contentView：
///    first responder 變成 `NSWindow` 時它會被跳過。
@MainActor
enum MainMenu {

    static func install(into app: NSApplication) {
        let mainMenu = NSMenu()

        // 先建：App 選單要把它收進去，而 AppKit 要有 `NSApp.servicesMenu` 才會去填。
        let services = servicesMenu()
        app.servicesMenu = services

        mainMenu.addItem(appMenu(services: services))
        mainMenu.addItem(fileMenu())
        mainMenu.addItem(editMenu())
        mainMenu.addItem(viewMenu())
        mainMenu.addItem(historyMenu())

        let windowResult = windowMenu()
        mainMenu.addItem(windowResult.item)
        app.windowsMenu = windowResult.menu

        app.mainMenu = mainMenu
    }

    /// 「服務」子選單。**空的 `NSMenu` 是正確做法**：內容由 AppKit 在開啟前填。
    private static func servicesMenu() -> NSMenu {
        NSMenu(title: "服務")
    }

    // MARK: - 各選單

    private static func appMenu(services: NSMenu) -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu()

        menu.addItem(named("關於 Scope", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        menu.addItem(.separator())
        let servicesItem = NSMenuItem(title: "服務", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        servicesItem.identifier = NSUserInterfaceItemIdentifier("ScopeServicesMenuItem")
        menu.addItem(servicesItem)
        menu.addItem(.separator())
        menu.addItem(named("隱藏 Scope", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(named("隱藏其他", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(named("顯示全部", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(named("結束 Scope", #selector(NSApplication.terminate(_:)), "q"))

        item.submenu = menu
        return item
    }

    private static func fileMenu() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "檔案")

        menu.addItem(named("前往網址…", #selector(BrowserWindowController.showOmnibox(_:)), "l"))
        menu.addItem(named("命令面板…", #selector(BrowserWindowController.showCommandPalette(_:)), "k"))
        menu.addItem(.separator())
        // 動作由 `AppDelegate` 接手，所以一個視窗都沒有時 ⌘N 照樣有效。
        menu.addItem(named("新視窗", #selector(AppDelegate.newWindow(_:)), "n", [.command]))
        menu.addItem(named("新分頁", #selector(BrowserWindowController.newTab(_:)), "t"))
        menu.addItem(named("關閉分頁", #selector(BrowserWindowController.closeTab(_:)), "w"))
        menu.addItem(named("關閉視窗", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]))
        menu.addItem(named("重開已關閉的分頁", #selector(BrowserWindowController.reopenClosedTab(_:)), "t", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(named("匯出用量報告…", #selector(BrowserWindowController.exportReport(_:)), "s", [.command, .shift]))
        menu.addItem(named("分享…", #selector(BrowserWindowController.sharePage(_:)), "k", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(named("下載項目", #selector(BrowserWindowController.toggleDownloadsPanel(_:)), "l", [.command, .option]))

        item.submenu = menu
        return item
    }

    private static func editMenu() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "編輯")

        // 標準動作沒有可引用的 Swift 宣告；用 `Selector(("..."))` 會出警告。
        menu.addItem(named("還原", NSSelectorFromString("undo:"), "z"))
        menu.addItem(named("重做", NSSelectorFromString("redo:"), "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(named("剪下", NSSelectorFromString("cut:"), "x"))
        menu.addItem(named("複製", NSSelectorFromString("copy:"), "c"))
        menu.addItem(named("貼上", NSSelectorFromString("paste:"), "v"))
        menu.addItem(named("全選", NSSelectorFromString("selectAll:"), "a"))
        menu.addItem(.separator())
        menu.addItem(named("尋找…", #selector(BrowserWindowController.showFindBar(_:)), "f"))
        menu.addItem(named("找下一個", #selector(BrowserWindowController.findNext(_:)), "g"))
        menu.addItem(named("找上一個", #selector(BrowserWindowController.findPrevious(_:)), "g", [.command, .shift]))

        item.submenu = menu
        return item
    }

    private static func viewMenu() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "檢視")

        menu.addItem(named("重新載入", #selector(BrowserWindowController.reloadPage(_:)), "r"))
        // 只有分頁正在載入時才可用（見 validate）。
        menu.addItem(named("停止載入", #selector(BrowserWindowController.stopLoading(_:)), ".", [.command]))
        menu.addItem(.separator())
        menu.addItem(named("用量面板", #selector(BrowserWindowController.toggleObservationPanel(_:)), "e", [.command, .shift]))
        menu.addItem(named("開發者工具", #selector(BrowserWindowController.showDevTools(_:)), "i", [.command, .option]))
        menu.addItem(named("批註模式（指／框）", #selector(BrowserWindowController.togglePinMode(_:)), "i", [.option, .shift]))
        menu.addItem(.separator())
        // 機型在工具列按鈕的右鍵選單。
        menu.addItem(named("手機檢視", #selector(BrowserWindowController.toggleMobileViewport(_:)), "m", [.command, .option]))
        // 不放全螢幕項目：AppKit 會自動注入一個，否則會出現兩個。

        item.submenu = menu
        return item
    }

    private static func historyMenu() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "歷史")

        menu.addItem(named("上一頁", #selector(BrowserWindowController.goBack(_:)), "["))
        menu.addItem(named("下一頁", #selector(BrowserWindowController.goForward(_:)), "]"))

        item.submenu = menu
        return item
    }

    private static func windowMenu() -> (item: NSMenuItem, menu: NSMenu) {
        let item = NSMenuItem()
        let menu = NSMenu(title: "視窗")

        menu.addItem(named("縮到最小", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(named("縮放", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        // keyEquivalent 寫 `{`／`}` 而 mask 只有 ⌘：AppKit 會把 ⇧ 算進字元，顯示成 ⇧⌘[。
        // 選單項目只能掛一個鍵，其餘快捷鍵在 `ScopeApplication.sendEvent` 攔下。
        menu.addItem(named("顯示上一個分頁", #selector(BrowserWindowController.previousTab(_:)), "{", [.command]))
        menu.addItem(named("顯示下一個分頁", #selector(BrowserWindowController.nextTab(_:)), "}", [.command]))
        menu.addItem(.separator())

        // ⌘9 是「最後一個」（tag 8）。
        for index in 1...9 {
            let title = index == 9 ? "最後一個分頁" : "分頁 \(index)"
            let menuItem = named(
                title,
                #selector(BrowserWindowController.selectTab(_:)),
                "\(index)",
                [.command],
                tag: index - 1
            )
            menu.addItem(menuItem)
        }

        item.submenu = menu
        return (item, menu)
    }

    // MARK: - 輔助

    private static func named(
        _ title: String,
        _ action: Selector,
        _ key: String = "",
        _ mask: NSEvent.ModifierFlags = .command,
        tag: Int = 0
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty {
            item.keyEquivalentModifierMask = mask
        }
        item.tag = tag
        return item
    }
}
