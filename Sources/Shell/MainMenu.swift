import AppKit

/// 選單列。
///
/// 全部程式化建立，不用 xib/storyboard。
///
/// 兩個原則：
/// 1. **快捷鍵由選單項目承載**（`keyEquivalent`），不另設一套鍵盤處理。
///    這樣選單會顯示快捷鍵、使用者可自行改、也不會出現兩條處理路徑。
/// 2. **項目一律 nil target**，動作沿 responder chain 找 `BrowserWindowController`。
///    選它而不是 contentView：window 的 nextResponder 就是 window controller，
///    所以它一定在鏈上；而 first responder 一旦變成 `NSWindow`（關掉分頁之後
///    就會），contentView 會被跳過，動作就找不到了。
///    這樣 M1 之後 web view 成為 first responder 也照樣可用。
///
/// 目前六個選單（App / 檔案 / 編輯 / 檢視 / 歷史 / 視窗）。
/// 刻意不做 Help —— 空殼的說明選單比沒有更差，等有文件再加。
@MainActor
enum MainMenu {

    static func install(into app: NSApplication) {
        let mainMenu = NSMenu()

        // 服務選單先建：App 選單要把它收進去，而 AppKit 是「有一個
        // `NSApp.servicesMenu` 才會去填它」。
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

    /// 「服務」子選單。
    ///
    /// **空的 `NSMenu` 是正確做法**：內容由 AppKit 每次開啟前填（那是系統與
    /// 其他 app 的事，不是我們的）。我們的工作只有兩件 —— 把它放進 App 選單，
    /// 以及在 `Info.plist` 宣告自己的服務（`NSServices`）。
    ///
    /// 宣告了但沒有 `NSApp.servicesMenu` 的症狀：**別的 app** 看得到
    /// 「用 Scope 開啟」，**我們自己**的選單裡卻沒有「服務」——
    /// 而使用者會以為那個 app 沒有支援服務。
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
        // ⌘N 跟 Safari／Chrome 一樣：開一個新視窗（附一個空白分頁）。
        // target 是 nil，動作沿 responder chain 一路走到 `AppDelegate` ——
        // 所以就算一個視窗都沒有（全部關掉之後），⌘N 照樣有效。
        menu.addItem(named("新視窗", #selector(AppDelegate.newWindow(_:)), "n", [.command]))
        menu.addItem(named("新分頁", #selector(BrowserWindowController.newTab(_:)), "t"))
        menu.addItem(named("關閉分頁", #selector(BrowserWindowController.closeTab(_:)), "w"))
        menu.addItem(named("關閉視窗", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]))
        menu.addItem(named("重開已關閉的分頁", #selector(BrowserWindowController.reopenClosedTab(_:)), "t", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(named("匯出用量報告…", #selector(BrowserWindowController.exportReport(_:)), "s", [.command, .shift]))
        // ⌘⇧K 是「分享」自己的鍵（不是任何系統保留鍵）。刻意不放進工具列：
        // 我們的工具列只有網址欄，多一粒按鈕會令它變成 Chrome 的樣子。
        menu.addItem(named("分享…", #selector(BrowserWindowController.sharePage(_:)), "k", [.command, .shift]))
        menu.addItem(.separator())
        // ⌥⌘L 跟 Safari 一樣。刻意不用 ⌘⇧J（Chrome 的「下載」是 ⌘⇧J 之外的
        // 位置其實是 DevTools）—— 學一半的快捷鍵比沒有更難記。
        menu.addItem(named("下載項目", #selector(BrowserWindowController.toggleDownloadsPanel(_:)), "l", [.command, .option]))

        item.submenu = menu
        return item
    }

    private static func editMenu() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "編輯")

        // 標準動作沒有可引用的 Swift 宣告（它們是 responder chain 上的 informal
        // action），所以用 NSSelectorFromString。用 `Selector(("..."))` 會出警告。
        menu.addItem(named("還原", NSSelectorFromString("undo:"), "z"))
        menu.addItem(named("重做", NSSelectorFromString("redo:"), "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(named("剪下", NSSelectorFromString("cut:"), "x"))
        menu.addItem(named("複製", NSSelectorFromString("copy:"), "c"))
        menu.addItem(named("貼上", NSSelectorFromString("paste:"), "v"))
        menu.addItem(named("全選", NSSelectorFromString("selectAll:"), "a"))
        menu.addItem(.separator())
        // 尋找放在「編輯」而不是「檢視」：使用者找的是文字，不是畫面元素，
        // 而且他的手指已經記得 ⌘F 在這一組。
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
        // ⌘. 跟 Safari／Chrome 一樣。只有分頁正在載入時才可用（見 validate）。
        menu.addItem(named("停止載入", #selector(BrowserWindowController.stopLoading(_:)), ".", [.command]))
        menu.addItem(.separator())
        // ⌘⇧E：用量面板。與 Chrome 的 ⌘⇧J（DevTools）不同鍵，因為這不是 DevTools ——
        // 它是我們自己的 L1 觀測層，將來會與 trace 按鈕放在一起。
        menu.addItem(named("用量面板", #selector(BrowserWindowController.toggleObservationPanel(_:)), "e", [.command, .shift]))
        // ⌥⌘I：與 Chrome／Safari 同一個鍵。開的是 Chromium 自己的 DevTools（獨立視窗）。
        menu.addItem(named("開發者工具", #selector(BrowserWindowController.showDevTools(_:)), "i", [.command, .option]))
        // ⌥⇧I：與 tools/ui-pin-vite 同一個鍵。任何網頁都可以指元素／框範圍寫批註。
        menu.addItem(named("批註模式（指／框）", #selector(BrowserWindowController.togglePinMode(_:)), "i", [.option, .shift]))
        menu.addItem(.separator())
        // ⌥⌘M：桌面 ↔ 手機視口。機型在工具列按鈕的右鍵選單。
        menu.addItem(named("手機檢視", #selector(BrowserWindowController.toggleMobileViewport(_:)), "m", [.command, .option]))
        // 全螢幕刻意不放自己的項目：AppKit 會自動為「檢視」選單注入一個，
        // 兩者並存會出現兩個全螢幕。系統注入那個會隨 zh-Hant 在地化變中文。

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
        // ⇧⌘[ / ⇧⌘] 是 Safari 與 Chrome 在 macOS 上的主要鍵。keyEquivalent 寫
        // "{" / "}" 而 mask 只有 ⌘：AppKit 會把 ⇧ 算進字元本身，於是比對 ⌘⇧[ 並
        // 在選單顯示成 ⇧⌘[。
        // ⌃Tab／⌃⇧Tab 與 Chrome 的 ⌥⌘←／⌥⌘→ 也照樣有效，但選單項目只能掛一個鍵，
        // 所以那幾個在 `ScopeApplication.sendEvent` 攔下來。
        menu.addItem(named("顯示上一個分頁", #selector(BrowserWindowController.previousTab(_:)), "{", [.command]))
        menu.addItem(named("顯示下一個分頁", #selector(BrowserWindowController.nextTab(_:)), "}", [.command]))
        menu.addItem(.separator())

        // ⌘1–⌘8 直接選第 n 個；⌘9 是「最後一個」（tag 8 的語義由 validation 處理）。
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
