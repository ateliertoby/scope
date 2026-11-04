import AppKit
import CEFContent

/// 佈局診斷。
///
/// 兩個入口：
///  - `--dump-layout`：不開視窗迴圈，建好視窗、開 10 個 tab 後印出視圖樹並結束。
///  - `SCOPE_DUMP_AFTER=<秒>`：正常啟動，N 秒後印出**真實運行中**的視圖樹並結束。
///
/// 為什麼要兩個：無頭模式算出來的佈局可能與畫面實際顯示不同（約束在視窗上屏後
/// 才最終確定）。第一次就撞到這個差異 —— headless 說 tab strip 貼在 titlebar 之下，
/// 實機卻是內容區蓋住它。所以診斷必須能在真實狀態下取樣。
@MainActor
enum LayoutDump {

    // MARK: - 入口

    static func runHeadless() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let controller = BrowserWindowController()
        guard let window = controller.window else {
            print("dump-layout: 視窗未建立")
            exit(2)
        }
        for _ in 1..<10 {
            controller.openNewTab()
        }
        window.contentView?.layoutSubtreeIfNeeded()

        print("== headless（未上屏）==")
        report(window: window)
        exit(0)
    }

    /// 印出選單在指定分頁數下的實際啟用狀態（`SCOPE_DUMP_TABS`）。
    ///
    /// 必須在**真實運行**才準確：無 key window 時，nil-target 的動作找不到 responder，
    /// 全部項目都會灰 —— 我最初兩次實作都量到這個假結果。
    ///
    /// 而 `NSApp.activate` 是**異步**的：activate 完同一個 run loop turn 內讀
    /// `keyWindow` 仍然是 nil。所以「啟用 + 開 tab」與「量測」必須分成兩個 timer。
    static func scheduleLiveMenuDump(after seconds: Double) {
        let target = Int(ProcessInfo.processInfo.environment["SCOPE_DUMP_TABS"] ?? "1") ?? 1

        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first
                else {
                    print("dump-menu: 找不到視窗控制器")
                    exit(2)
                }
                while controller.tabCount < target {
                    controller.openNewTab()
                }
                NSApp.windows.first(where: { $0.isVisible })?.makeKeyAndOrderFront(nil)
            }
        }

        Timer.scheduledTimer(withTimeInterval: seconds + 0.6, repeats: false) { _ in
            MainActor.assumeIsolated {
                // 每個進程只 dump 一次：`NSMenu.update()` 會令 AppKit 重複注入
                // 系統項目（自動填入／聽寫／表情符號），dump 兩次會看到重複。
                dumpMenus(label: "\(target) 個分頁")
                exit(0)
            }
        }
    }

    /// 開命令面板並檢查焦點是否真的落在輸入框。
    ///
    /// 這是 C5 唯一無法用肉眼以外方式驗證的關鍵點：`NSPanel` 是 borderless，
    /// 預設不能成為 key window；而 SwiftUI 的 TextField 是否取得 field editor
    /// 也只能靠 firstResponder 判斷。若不是 NSTextView，打字就不會進輸入框。
    static func scheduleLivePaletteDump(after seconds: Double) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first
                else {
                    print("dump-palette: 找不到視窗控制器")
                    exit(2)
                }
                controller.debugShowPalette()
            }
        }

        Timer.scheduledTimer(withTimeInterval: seconds + 0.8, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let panel = NSApp.windows.first(where: { $0 is PalettePanel }) else {
                    print("dump-palette: 找不到面板")
                    exit(2)
                }
                print("panel visible=\(panel.isVisible) key=\(panel.isKeyWindow) frame=\(panel.frame)")
                let responder = panel.firstResponder
                print("firstResponder=\(responder.map { String(describing: type(of: $0)) } ?? "nil")")
                if let editor = responder as? NSTextView {
                    print("field editor 存在，可打字；string=\(editor.string)")
                } else {
                    print("警告：firstResponder 不是 NSTextView，打字可能不會進輸入框")
                }
                exit(0)
            }
        }
    }

    /// 診斷用：`SCOPE_SEND_KEYS="t,w,w"` —— 代你按 ⌘T／⌘W，驗證選單快捷鍵真的走通。
    ///
    /// 為什麼要這個：⌘T 冇反應這類問題，根因通常在 **responder chain 斷了**
    /// （選單項目是 nil-target，找不到實作它的 responder 就會被灰掉，按鍵等於
    /// 沒按）。而這個鏈是否完整，只有真的送一次 key equivalent 才驗得到。
    ///
    /// 用 `mainMenu.performKeyEquivalent(with:)` 而不是 CGEvent：不需要
    /// Accessibility 權限，也不會移動你的游標或打進別的 app。
    static func scheduleKeySequence(after seconds: Double, keys: [String], interval: Double = 1.2) {
        for (index, key) in keys.enumerated() {
            Timer.scheduledTimer(withTimeInterval: seconds + Double(index) * interval, repeats: false) { _ in
                MainActor.assumeIsolated {
                    guard let controller = NSApp.windows
                        .compactMap({ $0.windowController as? BrowserWindowController })
                        .first
                    else {
                        print("key-test: 找不到視窗控制器")
                        exit(2)
                    }
                    guard let window = controller.window else {
                        print("key-test: 沒有視窗")
                        exit(2)
                    }

                    let responder = window.firstResponder
                    let responderName = responder.map { String(describing: type(of: $0)) } ?? "nil"
                    print("key-test: ⌘\(key.uppercased()) 之前 分頁數=\(controller.tabCount)"
                          + " firstResponder=\(responderName)")
                    let handled = sendCommandKey(key, in: window)
                    print("key-test: ⌘\(key.uppercased()) handled=\(handled)"
                          + " 之後 分頁數=\(controller.tabCount)")
                    // 再讀一次（0.4 秒後）與即時值並排。
                    //
                    // 為什麼需要：`分頁數=0` 有兩種完全不同的原因 ——
                    // 「根本沒有建立」與「建立了又立刻被關掉」。只讀即時值
                    // 分不出來，而兩種原因要查的地方完全不同。
                    // 另外印出視窗數：如果有第二個視窗，即時值可能讀錯視窗。
                    Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { _ in
                        MainActor.assumeIsolated {
                            let allTabs = NSApp.windows
                                .compactMap { $0.windowController as? BrowserWindowController }
                                .map(\.tabCount)
                            print("key-test: ⌘\(key.uppercased()) 稍後 分頁數=\(controller.tabCount)"
                                  + " 視窗=\(NSApp.windows.count)"
                                  + " 各視窗分頁=\(allTabs)")
                        }
                    }
                    // 再讀一次（0.4 秒後）與即時值並排。
                    //
                    // 為什麼需要：`分頁數=0` 有兩種完全不同的原因 ——
                    // 「根本沒有建立」與「建立了又立刻被關掉」。只讀即時值
                    // 分不出來，而兩種原因要查的地方完全不同。
                    // 另外印出視窗數：如果有第二個視窗，即時值可能讀錯視窗。
                    Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { _ in
                        MainActor.assumeIsolated {
                            let allTabs = NSApp.windows
                                .compactMap { $0.windowController as? BrowserWindowController }
                                .map(\.tabCount)
                            print("key-test: ⌘\(key.uppercased()) 稍後 分頁數=\(controller.tabCount)"
                                  + " 視窗=\(NSApp.windows.count)"
                                  + " 各視窗分頁=\(allTabs)")
                        }
                    }
                }
            }
        }
    }

    /// 診斷用：`SCOPE_FOCUS_SWITCH_TEST=N` —— 分頁切換之後，鍵盤焦點有沒有跟著走。
    ///
    /// 這是 C2 真正會壞的那條路：切換分頁只是把舊 view 隱藏、新 view 顯示，
    /// 但 **first responder 不會自動跟著換**。如果它留在已隱藏的那個分頁上，
    /// 使用者打字就會打進一個看不見的頁面 —— 沒有錯誤、沒有 beep，只是沒反應。
    ///
    /// 單一分頁的焦點測試（`SCOPE_INPUT_TEST`）抓不到這個：CEF 在建立 browser
    /// 時會自己搶焦點，所以「只有一個分頁」的情況下舊 code 也會綠。
    static func scheduleFocusSwitchTest(after seconds: Double) {
        // 不可以直接排 Timer：這個函式是在 `boot()` 裡呼叫的，那時
        // `CefInitialize`（~0.6s）與視窗建立都還沒發生，run loop 一開波
        // 就會把「已經到期」的 timer 一次過補跑 —— 實測第一版就是這樣，
        // 三個步驟在同一毫秒觸發，量到的分頁數全部錯位。
        waitForBrowserWindow { controller, window in
            scheduleFocusSteps(controller: controller, window: window, after: seconds)
        }
    }

    private static func waitForBrowserWindow(
        attempt: Int = 0,
        _ body: @escaping @MainActor (BrowserWindowController, NSWindow) -> Void
    ) {
        guard attempt < 100 else {
            print("focus-test: 等不到可見的視窗")
            exit(2)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                if let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first,
                    let window = controller.window,
                    window.isVisible {
                    body(controller, window)
                } else {
                    waitForBrowserWindow(attempt: attempt + 1, body)
                }
            }
        }
    }

    private static func scheduleFocusSteps(controller: BrowserWindowController,
                                           window: NSWindow,
                                           after seconds: Double) {
        // 一步一步串起來，不是一次過排一堆 timer。
        //
        // 為什麼：`CefRunMessageLoop` 啟動之後，第一次為新 profile 建立
        // renderer 會阻塞主執行緒約 2–3 秒。一次過排的 timer 會在那段期間
        // 全部到期，run loop 一恢復就一次過補跑 —— 三個步驟落在同一毫秒，
        // 量到的分頁數全部錯位（第一版就是這樣）。
        // 串起來之後每一步都等前一步「完成 + 0.6s」，阻塞只會令它變慢，不會亂序。
        runFocusStep(0, steps: [
            (nil, "初始（1 個分頁）"),
            ("t", "⌘T 開第二個分頁"),
            ("1", "⌘1 切回第一個"),
            ("2", "⌘2 切回第二個"),
            ("w", "⌘W 關掉第二個"),
            ("w", "⌘W 關掉最後一個（0 個分頁）"),
            ("t", "⌘T 由 0 個分頁開新的"),
        ], controller: controller, window: window, warmUp: max(seconds, 1.0))
    }

    private static func runFocusStep(_ index: Int,
                                     steps: [(String?, String)],
                                     controller: BrowserWindowController,
                                     window: NSWindow,
                                     warmUp: Double) {
        guard index < steps.count else {
            print("focus-test: 完成")
            exit(0)
        }
        let (key, label) = steps[index]
        let wait = index == 0 ? warmUp : 0.6

        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            MainActor.assumeIsolated {
                if let key {
                    _ = sendCommandKey(key, in: window)
                }
                // 讓選單動作與 CEF 的焦點回呼跑完再量。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    MainActor.assumeIsolated {
                        reportFocus(label, controller: controller, window: window)
                        runFocusStep(index + 1, steps: steps, controller: controller,
                                     window: window, warmUp: warmUp)
                    }
                }
            }
        }
    }

    /// 診斷用：`SCOPE_OMNIBOX_TEST=N` —— 網址欄的完整路徑。
    ///
    /// 驗四件事：⌘L 之後焦點在輸入框、Enter 之後網址欄收起、網址真的載入了、
    /// 焦點交回頁面。第三點只看 `currentURL`（`load()` 會立即設定），所以
    /// 不依賴網絡 —— 沒有網也一樣能斷言。
    static func scheduleOmniboxTest(after seconds: Double) {
        waitForBrowserWindow { controller, window in
            DispatchQueue.main.asyncAfter(deadline: .now() + max(seconds, 1.0)) {
                MainActor.assumeIsolated {
                    controller.debugShowOmnibox()
                    checkOmnibox("網址欄顯示", controller.debugOmniboxVisible)

                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        MainActor.assumeIsolated {
                            // field editor 是 NSTextView；沒有它，打字不會進輸入框。
                            checkOmnibox("焦點在網址欄（field editor）",
                                         window.firstResponder is NSTextView)
                            checkOmnibox("開啟時預填目前網址或留空",
                                         controller.debugOmniboxVisible)

                            controller.debugTypeInOmnibox("example.com")
                            controller.debugCommitOmnibox()
                            checkOmnibox("Enter 之後網址欄收起", !controller.debugOmniboxVisible)

                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                MainActor.assumeIsolated {
                                    let url = controller.debugActiveSurface?.currentURL?.absoluteString ?? "nil"
                                    checkOmnibox("example.com → https://example.com（實際：\(url)）",
                                                 url.hasPrefix("https://example.com"))

                                    let surface = controller.debugActiveSurface as? CEFSurface
                                    checkOmnibox("焦點交回頁面",
                                                 isInside(window.firstResponder as? NSView,
                                                          surface?.debugContentResponderView))
                                    finishOmnibox()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static var omniboxFailures: [String] = []

    private static func checkOmnibox(_ label: String, _ passed: Bool) {
        print("  \(passed ? "PASS" : "FAIL")  \(label)")
        if !passed {
            omniboxFailures.append(label)
        }
    }

    private static func finishOmnibox() {
        print("")
        if omniboxFailures.isEmpty {
            print("結果：PASS（網址欄）")
            exit(0)
        }
        print("結果：FAIL —— \(omniboxFailures.joined(separator: "、"))")
        exit(2)
    }

    private static func reportFocus(_ label: String, controller: BrowserWindowController,
                                    window: NSWindow) {
        let responder = window.firstResponder as? NSView
        let surface = controller.debugActiveSurface as? CEFSurface
        let content = surface?.debugContentResponderView
        let inside = isInside(responder, content)
        let responderName = responder.map { String(describing: type(of: $0)) } ?? "nil"
        let index = controller.debugActiveIndex.map { String($0 + 1) } ?? "-"
        // 0 個分頁時「焦點在內容」不適用：沒有內容，first responder 是 nil
        // 才是正確的。這一條不可以當成失敗，否則回歸會永遠紅。
        if controller.tabCount == 0 {
            print("focus-test: t=\(stamp()) \(label)｜分頁=0｜無分頁，焦點不適用")
            return
        }
        print("focus-test: t=\(stamp()) \(label)｜分頁=\(controller.tabCount) active=\(index)"
              + "｜firstResponder=\(responderName)｜焦點在當前分頁內容=\(inside ? "Y" : "N")")
    }

    private static func stamp() -> String {
        String(format: "%.1f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
    }

    private static func isInside(_ view: NSView?, _ ancestor: NSView?) -> Bool {
        guard let ancestor else { return false }
        var current = view
        while let node = current {
            if node === ancestor { return true }
            current = node.superview
        }
        return false
    }

    /// 送一個 ⌘ 快捷鍵，走的是主選單的 key equivalent 路徑。
    ///
    /// `internal` 而非 private：C4 的導航診斷（`NavigationDiagnostics`）也要用
    /// 它驗 ⌘1–⌘9，而那一條路徑必須與真人按鍵完全相同（nil-target 動作要靠
    /// key window 的 responder chain 找 target）。
    static func sendCommandKey(_ key: String, in window: NSWindow) -> Bool {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: key,
            charactersIgnoringModifiers: key,
            isARepeat: false,
            keyCode: 0
        ) else {
            return false
        }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// 診斷用：`SCOPE_CLOSE_TAB_AFTER=N` —— N 秒後開一個分頁（⌘T），
    /// 再 1 秒後關掉它（⌘W），再 3 秒後印狀態並退出。
    ///
    /// 這一條在追一個真實 bug：⌘T 之後關分頁會令 app 消失，但沒有留下
    /// crash report（CEF 有自己的 crash handler）。所以要有一個能重跑、
    /// 而且會停在崩潰前後的確定性路徑。
    static func scheduleTabChurn(after seconds: Double) {
        // 關閉時機可調：`SCOPE_CHURN_GAP=0` 是「同一個 turn，建立途中就關」
        // —— use-after-free 的那條路徑（實測未修時退出碼 139）。
        // 預設 1.5s 是「已經建立完成」的普通情況。
        let gap = ProcessInfo.processInfo.environment["SCOPE_CHURN_GAP"].flatMap(Double.init) ?? 1.5

        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first
                else {
                    print("tab-churn: 找不到視窗控制器")
                    exit(2)
                }
                print("tab-churn: 開第二個分頁（window visible=\(controller.window?.isVisible ?? false)）")
                controller.openNewTab()
                print("tab-churn: 開完之後 window visible=\(controller.window?.isVisible ?? false)")

                // gap == 0：同一個 run loop turn 內立刻關掉。
                //
                // 這是唯一能穩定踩到「`CreateBrowser` 在途」那條路徑的方法：
                // `OnAfterCreated` 通常在 20ms 內就到了（about:blank 很快），
                // 用任何正數的 delay 都會晚於它。同一個 turn 內關，`_creating`
                // 必定仍然是 true。
                if gap <= 0 {
                    print("tab-churn: 立即關掉（同一 turn，browser 應仍在建立中）")
                    controller.debugCloseActiveTab()
                    print("tab-churn: 立即關閉已回傳，分頁數 \(controller.tabCount)")
                }
            }
        }

        if gap > 0 {
            Timer.scheduledTimer(withTimeInterval: seconds + gap, repeats: false) { _ in
                MainActor.assumeIsolated {
                    guard let controller = NSApp.windows
                        .compactMap({ $0.windowController as? BrowserWindowController })
                        .first
                    else {
                        exit(2)
                    }
                    print("tab-churn: 關掉 active 分頁（分頁數 \(controller.tabCount)）")
                    controller.debugCloseActiveTab()
                    print("tab-churn: close 已回傳")
                }
            }
        }

        // 再關一次：把最後一個分頁也關掉（分頁數 0）。這條路會走到
        // `container.hideAll()`，是另一個容易出錯的狀態。
        Timer.scheduledTimer(withTimeInterval: seconds + 3, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first
                else { exit(2) }
                print("tab-churn: 關掉最後一個分頁（分頁數 \(controller.tabCount)）")
                controller.debugCloseActiveTab()
                print("tab-churn: 第二次 close 已回傳，分頁數 \(controller.tabCount)")
            }
        }

        Timer.scheduledTimer(withTimeInterval: seconds + 7, repeats: false) { _ in
            MainActor.assumeIsolated {
                let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first
                print("tab-churn: 全程無 crash，最後分頁數 \(controller?.tabCount ?? -1)")
                exit(0)
            }
        }
    }

    private static func dumpMenus(label: String) {
        // 從 shell 直接執行的 GUI app 不一定被啟用；未被啟用時沒有 key window，
        // nil-target 的項目會全部灰掉。強制啟用，否則量到的是「視窗沒焦點」而不是驗證邏輯。
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.isVisible })?.makeKeyAndOrderFront(nil)

        guard let main = NSApp.mainMenu else {
            print("dump-menu: 沒有主選單")
            return
        }
        main.update()

        // ⚠️ `main.update()` 之後讀 `item.isEnabled` **不一定**反映剛剛的驗證：
        // 實測關掉最後一個分頁之後，這裡仍然讀到「關閉分頁 ON」，但同一刻
        // `SCOPE_MENU_TRACE` 顯示 `validateMenuItem` 回的是 false。
        // 所以這份 dump 只作參考；要判斷驗證真假，看 controller 的 state
        // （下面這行）或 `SCOPE_MENU_TRACE` 的 validate 記錄。
        if let controller = NSApp.windows
            .compactMap({ $0.windowController as? BrowserWindowController })
            .first {
            let commandState = controller.debugCommandState
            print("  分頁數=\(controller.tabCount) canClose=\(commandState.canCloseTab)"
                  + " canReopen=\(commandState.canReopenClosedTab) canReload=\(commandState.canReload)")
        }

        let keyWindow = NSApp.keyWindow
        let responder = keyWindow?.firstResponder
        print("== 選單：\(label) ==")
        print("  keyWindow=\(keyWindow == nil ? "nil" : "有") firstResponder=\(responder.map { String(describing: type(of: $0)) } ?? "nil")")

        for topItem in main.items {
            guard let submenu = topItem.submenu else { continue }
            submenu.update()
            var lines: [String] = []
            for item in submenu.items where !item.isSeparatorItem {
                let key = shortcutLabel(item)
                let padded = key.isEmpty ? "-" : key
                lines.append("\(item.title) [\(padded)] \(item.isEnabled ? "ON" : "off")")
            }
            print("  [\(submenu.title)] " + lines.joined(separator: " | "))
        }
    }

    private static func shortcutLabel(_ item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        var label = ""
        let mask = item.keyEquivalentModifierMask
        if mask.contains(.control) { label += "⌃" }
        if mask.contains(.option) { label += "⌥" }
        if mask.contains(.shift) { label += "⇧" }
        if mask.contains(.command) { label += "⌘" }
        if item.keyEquivalent == "\t" {
            label += "⇥"
        } else {
            label += item.keyEquivalent.uppercased()
        }
        return label
    }

    /// 診斷用：`SCOPE_OPEN_PANEL=1` 時在 N 秒後打開用量面板（不退出）。
    ///
    /// 為什麼需要：面板的外觀只有人看得出來，而 `⌘⇧E` 在自動化裡送不到
    /// （需要 Accessibility 權限）。這條路徑與選單項一樣走
    /// `debugSetObservationPanel`。
    static func schedulePanelOpen(after seconds: Double = 3) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first else { return }
                controller.debugSetObservationPanel(true)
                print("[scope] 用量面板已打開（SCOPE_OPEN_PANEL）；外觀 "
                      + controller.debugPanelAppearance)
            }
        }
    }

    /// 診斷用：`SCOPE_VISIT_SITES="url1,url2"` —— 開機幾秒後開幾個真網站。
    ///
    /// 用途只有一個：令截圖／人工檢查看得到「有數字的」用量面板。
    /// 預設那一版只有一個 about:blank，面板永遠是 1 行 0%。
    static func scheduleSiteOpen(_ raw: String, after seconds: Double = 3) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first else { return }
                let urls = raw.split(separator: ",").compactMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
                for url in urls {
                    controller.openNewTab(url: url)
                }
                print("[scope] 已開 \(urls.count) 個站（SCOPE_VISIT_SITES）")
            }
        }
    }

    /// 診斷用：`SCOPE_DRILL_PANEL=origins|origin` —— 開機幾秒後在面板裡點進去。
    ///
    /// 與 `schedulePanelOpen` 分開、而且晚 2 秒：SwiftUI 的 body 求值在
    /// 下一個 run loop 才發生，同一刻「鑽進去然後截圖」會拍到上一層。
    static func schedulePanelDrill(_ depth: String, after seconds: Double = 5) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first else { return }
                controller.debugPanelTapRow(0)
                if depth == "origin" {
                    controller.debugPanelTapOrigin(0)
                }
                print("[scope] 面板已鑽到 \(depth)（SCOPE_DRILL_PANEL）")
            }
        }
    }

    /// 在真實運行中安排一次 dump。
    static func scheduleLiveDump(after seconds: Double) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                print("== live（已上屏 \(seconds)s）==")
                if let window = NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first {
                    // 診斷用：`SCOPE_SHOW_OMNIBOX=1` 時先顯示網址欄再截圖。
                    // 網址欄是純 AppKit，`cacheDisplay` 拍得到（CEF 內容拍不到）。
                    if ProcessInfo.processInfo.environment["SCOPE_SHOW_OMNIBOX"] != nil,
                       let controller = window.windowController as? BrowserWindowController {
                        controller.debugShowOmnibox()
                    }
                    // 注意：面板的開啟與鑽取**不在這裡做**。
                    //
                    // 原因：SwiftUI 的 body 求值在下一個 run loop 才發生，
                    // 在同一個時間點「鑽進去然後立刻截圖」會拍到上一層
                    // （第一次就是這樣，截圖顯示總覽，看起來像鑽取壞了）。
                    // 所以改用時間線：`SCOPE_OPEN_PANEL` 3 秒開面板、
                    // `SCOPE_DRILL_PANEL` 5 秒鑽進去，18 秒才截圖。
                    report(window: window)
                    if let dir = ProcessInfo.processInfo.environment["SCOPE_SNAPSHOT"] {
                        snapshot(window: window, into: dir)
                    }
                } else {
                    print("找不到視窗")
                }
                exit(0)
            }
        }
    }

    // MARK: - 截圖（不需要螢幕錄製權限）

    /// 用 view 自己的 `cacheDisplay` 渲染成 PNG。
    ///
    /// 這比 `screencapture` 可靠：不需要 Screen Recording 權限，
    /// 而且是「AppKit 認為應該畫出來的東西」，正好用來判斷是繪製問題還是遮蓋問題。
    private static func snapshot(window: NSWindow, into dir: String) {
        guard let root = window.contentView else { return }
        // 快照前先強制 layout + display，否則 layer 內容可能還沒生成。
        root.layoutSubtreeIfNeeded()
        root.displayIfNeeded()

        let base = URL(fileURLWithPath: dir)
        write(root, to: base.appendingPathComponent("root.png"))
        writeLayerTree(root, scale: window.backingScaleFactor,
                       to: base.appendingPathComponent("root-layer.png"))

        for subview in root.subviews {
            if subview is TabStripView {
                write(subview, to: base.appendingPathComponent("strip.png"))
            }
            if subview is ContentContainerView {
                write(subview, to: base.appendingPathComponent("content.png"))
            }
            if let panel = subview as? ObservationPanelView {
                write(panel, to: base.appendingPathComponent("panel.png"))
                writeLayerTree(panel, scale: window.backingScaleFactor,
                               to: base.appendingPathComponent("panel-layer.png"))
            }
        }
    }

    /// 直接渲染 layer tree。
    ///
    /// `cacheDisplay` 對 layer-backed 的子視圖不可靠（會漏掉），所以另外用
    /// `CALayer.render(in:)` 渲一次 —— 這一張才接近視窗實際合成的結果。
    private static func writeLayerTree(_ view: NSView, scale: CGFloat, to url: URL) {
        guard let layer = view.layer else {
            print("layer 樹渲染略過：\(type(of: view)) 沒有 layer（wantsLayer=\(view.wantsLayer)）")
            return
        }
        let width = Int(view.bounds.width * scale)
        let height = Int(view.bounds.height * scale)
        guard width > 0, height > 0 else {
            print("layer 樹渲染略過：bounds 為零")
            return
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            print("layer 樹渲染失敗：無法建立 context")
            return
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)

        guard let image = ctx.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
        print("layer 樹渲染 → \(url.lastPathComponent) (\(width)x\(height), wantsLayer=\(view.wantsLayer), layer.frame=\(layer.frame))")
    }

    private static func write(_ view: NSView, to url: URL) {
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            print("snapshot 略過 \(type(of: view))：bounds 為零")
            return
        }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("snapshot 失敗 \(type(of: view))：無法建立 bitmap")
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("snapshot 失敗 \(type(of: view))：無法編碼 PNG")
            return
        }
        do {
            try data.write(to: url)
            print("snapshot 寫出 \(url.lastPathComponent) (\(Int(view.bounds.width))x\(Int(view.bounds.height)))")
        } catch {
            print("snapshot 寫入失敗：\(error)")
        }
    }

    // MARK: - 報告

    private static func report(window: NSWindow) {
        print(String(format: "視窗 frame=%.0fx%.0f  contentLayoutRect=%.0fx%.0f  visible=%@  key=%@",
                     window.frame.width, window.frame.height,
                     window.contentLayoutRect.width, window.contentLayoutRect.height,
                     window.isVisible ? "Y" : "N",
                     window.isKeyWindow ? "Y" : "N"))

        guard let root = window.contentView else { return }
        print("root: \(type(of: root)) frame=\(rect(root.frame))")

        if let sublayers = root.layer?.sublayers {
            print("root.layer.sublayers = \(sublayers.count)")
            for (i, sublayer) in sublayers.enumerated() {
                let name = String(describing: type(of: sublayer))
                print("  sub[\(i)] \(name) frame=\(rect(sublayer.frame)) opacity=\(sublayer.opacity)")
            }
        } else {
            print("root.layer.sublayers = nil（root 沒有 layer）")
        }

        for (i, subview) in root.subviews.enumerated() {
            walk(subview, path: "[\(i)]", depth: 1)
        }
    }

    private static func walk(_ view: NSView, path: String, depth: Int) {
        let indent = String(repeating: "  ", count: depth)
        let layerInfo: String
        if let layer = view.layer {
            let subCount = layer.sublayers?.count ?? 0
            let hasContents = layer.contents != nil
            layerInfo = "L(frame=\(rect(layer.frame)) masks=\(layer.masksToBounds ? "Y" : "N") sub=\(subCount) contents=\(hasContents ? "Y" : "N") flip=\(layer.isGeometryFlipped))"
        } else {
            layerInfo = "L=nil"
        }

        print("\(indent)\(path) \(type(of: view)) \(rect(view.frame)) "
              + "hidden=\(view.isHidden ? "Y" : "N") "
              + "alpha=\(String(format: "%.2f", view.alphaValue)) "
              + "\(layerInfo) "
              + "subviews=\(view.subviews.count)")

        for (i, child) in view.subviews.enumerated() {
            walk(child, path: "\(path).\(i)", depth: depth + 1)
        }
    }

    private static func rect(_ r: NSRect) -> String {
        String(format: "(%.1f,%.1f %.1fx%.1f)", r.origin.x, r.origin.y, r.width, r.height)
    }
}
