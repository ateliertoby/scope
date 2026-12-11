import AppKit
import CEFContent

/// 佈局診斷：`--dump-layout` 在無頭模式印視圖樹；`SCOPE_DUMP_AFTER=<秒>` 在真實運行中印。
/// 約束在視窗上屏後才最終確定，所以兩者的結果可能不同。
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

    /// 印出選單在指定分頁數下的啟用狀態（`SCOPE_DUMP_TABS`）。沒有 key window 時全部項目都會灰。
    /// `NSApp.activate` 是異步的，所以「啟用 + 開 tab」與「量測」必須分成兩個 timer。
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
                // 每個進程只 dump 一次：`NSMenu.update()` 會令 AppKit 重複注入系統項目。
                dumpMenus(label: "\(target) 個分頁")
                exit(0)
            }
        }
    }

    /// 開命令面板並檢查焦點：borderless `NSPanel` 預設不能成為 key window，
    /// first responder 不是 NSTextView 就代表打字進不了輸入框。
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

    /// `SCOPE_SEND_KEYS="t,w,w"`：送 ⌘T／⌘W，驗證選單快捷鍵的 responder chain。
    /// 用 `performKeyEquivalent` 而不是 CGEvent，不需要 Accessibility 權限。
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

                    // 先確保 key window：否則 `performKeyEquivalent` 照樣回 true，但動作沒有人接。
                    WindowActivation.ensureKey(window) {
                        let responder = window.firstResponder
                        let responderName = responder.map { String(describing: type(of: $0)) } ?? "nil"
                        print("key-test: ⌘\(key.uppercased()) 之前 分頁數=\(controller.tabCount)"
                              + " firstResponder=\(responderName) isKey=\(window.isKeyWindow)")
                        let handled = sendCommandKey(key, in: window)
                        print("key-test: ⌘\(key.uppercased()) handled=\(handled)"
                              + " 之後 分頁數=\(controller.tabCount)")

                        // 0.4 秒後再讀一次，分辨「根本沒有建立」與「建立了又立刻被關掉」。
                        // 同時印視窗數，避免讀錯視窗。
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
    }

    /// `SCOPE_FOCUS_SWITCH_TEST=N`：分頁切換之後，first responder 有沒有跟著走。
    /// 單一分頁驗不到：CEF 建立 browser 時會自己搶焦點。
    static func scheduleFocusSwitchTest(after seconds: Double) {
        // 不可以直接排 Timer：`CefInitialize` 期間到期的 timer 會在 run loop 恢復時一次過補跑。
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
        // 逐步串起來，不可以一次過排 timer：第一次建立 renderer 會阻塞主執行緒 2–3 秒，
        // 之後全部 timer 會在同一刻補跑。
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
                // 等選單動作與 CEF 的焦點回呼跑完。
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

    /// `SCOPE_OMNIBOX_TEST=N`：⌘L 的焦點、Enter 之後收起、網址載入、焦點交回頁面。
    /// 只看 `currentURL`，所以不依賴網絡。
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
        // 0 個分頁時沒有內容可以取得焦點，first responder 是 nil 才正確。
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

    /// 經主選單的 key equivalent 送一個 ⌘ 快捷鍵，與真人按鍵同路。`NavigationDiagnostics` 也會用。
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

    /// `SCOPE_CLOSE_TAB_AFTER=N`：N 秒後 ⌘T，再 ⌘W，最後印狀態並退出。
    /// 用來重現開關分頁時的崩潰，CEF 的 crash handler 不會留下系統 crash report。
    static func scheduleTabChurn(after seconds: Double) {
        // `SCOPE_CHURN_GAP=0`：browser 建立途中就關，走 use-after-free 那條路徑。預設是建立完成之後才關。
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

                // 必須在同一個 run loop turn 內關：`OnAfterCreated` 很快就到，任何正數 delay 都會太遲。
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

        // 再關一次，去到 0 個分頁，會走 `container.hideAll()`。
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
        // 由 shell 執行的 GUI app 不一定被啟用；沒有 key window 的話，nil-target 的項目會全部變灰。
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.isVisible })?.makeKeyAndOrderFront(nil)

        guard let main = NSApp.mainMenu else {
            print("dump-menu: 沒有主選單")
            return
        }
        main.update()

        // `main.update()` 之後的 `item.isEnabled` 不一定反映最新的驗證，只作參考；
        // 要判斷真假，看 controller 的 state 或 `SCOPE_MENU_TRACE`。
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

    /// `SCOPE_OPEN_PANEL=1`：N 秒後打開用量面板（不退出），供人工檢查外觀。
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

    /// `SCOPE_VISIT_SITES="url1,url2"`：啟動後開幾個真網站，令用量面板有數字可看。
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

    /// `SCOPE_DRILL_PANEL=origins|origin`：在面板裡點進去。
    /// 要比 `schedulePanelOpen` 遲：SwiftUI 的 body 在下一個 run loop 才求值。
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

    static func scheduleLiveDump(after seconds: Double) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                print("== live（已上屏 \(seconds)s）==")
                if let window = NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first {
                    // `SCOPE_SHOW_OMNIBOX=1`：先顯示網址欄再截圖（AppKit 內容，`cacheDisplay` 拍得到）。
                    if ProcessInfo.processInfo.environment["SCOPE_SHOW_OMNIBOX"] != nil,
                       let controller = window.windowController as? BrowserWindowController {
                        controller.debugShowOmnibox()
                    }
                    // 面板的開啟與鑽取不可以在這裡做：SwiftUI 下一個 run loop 才求值，截圖會拍到上一層。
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

    /// 用 `cacheDisplay` 渲染成 PNG，不需要 Screen Recording 權限，可以分辨繪製問題與遮蓋問題。
    private static func snapshot(window: NSWindow, into dir: String) {
        guard let root = window.contentView else { return }
        // 先強制 layout + display，否則 layer 內容可能還沒生成。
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

    /// 直接渲染 layer tree：`cacheDisplay` 會漏掉 layer-backed 的子視圖。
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
