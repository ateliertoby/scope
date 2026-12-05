import AppKit
import Browser
import CEFContent
import Foundation

/// C1 的驗收台：新視窗連結（`OnBeforePopup`）與右鍵選單的動作通道。
///
/// 為什麼需要真的跑一次 app：`OnBeforePopup` 是 CEF 在**真的**被點了一個
/// `target="_blank"` 之後才呼叫的回呼。單元測試可以驗「決定」（選單該有甚麼
/// 項目、新分頁插在哪），但驗不到「CEF 有沒有叫我們」。這一層只有真 app 能答。
///
/// 用法：`SCOPE_POPUP_TEST=2 ./build/Scope.app/Contents/MacOS/Scope`
/// （數字 = 引擎啟動後等幾秒才開始，讓 CEF 有時間建立 browser）
@MainActor
enum PopupDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0

    /// 測試頁上的連結指向這個檔案（bundle 裡已經有，不需要網路）。
    private static var targetPageURL: URL {
        Bundle.main.url(forResource: "calibration", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-no-target.html")
    }

    static func scheduleIfRequested() {
        guard let delay = ProcessInfo.processInfo.environment["SCOPE_POPUP_TEST"].flatMap(Double.init) else {
            return
        }
        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { start() }
        }
    }

    private static func check(_ ok: Bool, _ message: String) {
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    // MARK: - 流程

    private static func urlItems(_ items: [[String: Any]]) -> [[String: Any]] {
        items.filter { ($0["atEnd"] as? Bool) != true }
    }

    private static func start() {
        guard let controller = NSApp.windows
            .compactMap({ $0.windowController as? BrowserWindowController })
            .first else {
            print("FAIL  找不到主視窗")
            return finish()
        }
        self.controller = controller

        guard let surface = controller.debugActiveCEFSurface else {
            print("FAIL  目前分頁沒有 CEFSurface（引擎沒有起來？）")
            return finish()
        }

        // --- 第一部分：選單的決定與執行（同步，不需要等頁面）---

        // 「檢查元素」（26505）每個情境都有，這裡只看連結／圖片那幾項。
        let blank = urlItems(surface.debugContextMenuItems(link: nil, image: nil))
        check(blank.isEmpty, "空白處：沒有自訂項目（選單不會出現「在新分頁開啟連結」）")

        let imageURL = URL(string: "https://example.com/pixel.png")!
        let imageOnly = urlItems(surface.debugContextMenuItems(link: nil, image: imageURL))
        check(imageOnly.count == 2, "圖片：2 個自訂項目")
        check(imageOnly.first?["title"] as? String == "在新分頁開啟圖片",
              "圖片的第一個項目是「在新分頁開啟圖片」")

        let linkURL = targetPageURL
        let linkItems = urlItems(surface.debugContextMenuItems(link: linkURL, image: nil))
        check(linkItems.count == 2, "連結：2 個自訂項目")
        check(linkItems.first?["title"] as? String == "在新分頁開啟連結",
              "連結的第一個項目是「在新分頁開啟連結」")
        // 命令 id 必須是 Swift 那邊宣告的那一個，否則按下去會觸發別的東西。
        check(linkItems.first?["command"] as? Int == 26501,
              "命令 id 是 26501（CEF user 區間）")

        let before = controller.debugTabs.count
        let acted = surface.debugPerformContextMenuCommand(26501, link: linkURL, image: nil)
        check(acted, "「在新分頁開啟連結」回報已處理")
        check(controller.debugTabs.count == before + 1, "選單命令真的開了一個新分頁")
        check(controller.debugTabs.last?.url == linkURL.absoluteString,
              "新分頁的網址就是右鍵那一條連結")

        // --- 第二部分：頁面自己開新視窗（真的要經過 CEF）---

        // 一定要先 activate：視窗不是 key 的時候，送進去的滑鼠事件
        // 只會被當成「點一下把視窗帶到前面」，不會傳給網頁內容。
        // 這與 `regress.sh` 用 `run_app_activated` 跑輸入測試是同一個原因。
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.makeKeyAndOrderFront(nil)
        writeTestPage()
        controller.openNewTab(url: testPageURL)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            MainActor.assumeIsolated { clickLink() }
        }
    }

    private static func clickLink() {
        guard let controller, let surface = controller.debugActiveCEFSurface,
              let contentView = surface.debugContentResponderView,
              let window = contentView.window else {
            print("FAIL  測試頁沒有可點的內容 view")
            return finish()
        }
        let tabsBefore = controller.debugTabs.count
        let originTab = controller.debugTabs.last
        let originBefore = surface.currentURL?.absoluteString

        // 先問頁面「連結在哪裡」，再把真的滑鼠事件送到那個座標。
        //
        // 為什麼不用 `element.click()`：那是**合成**事件，Blink 當它沒有使用者
        // 手勢，開新視窗會被 popup blocker 攔下來 —— 而那個攔截發生在
        // `OnBeforePopup` 之前，所以我們看不到任何回呼。第一版就是這樣得出
        // 「我們的新視窗支援壞了」這個錯結論（其實是測試方法本身被攔）。
        // 真的滑鼠事件（NSEvent 送進 window）才算使用者手勢，與人手點擊同路。
        let rectScript = "(function(){var r=document.getElementById('new').getBoundingClientRect();"
            + "return r.left+','+r.top+','+r.width+','+r.height;})()"
        surface.debugProbe(rectScript) { result in
            let parts = result.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 4 else {
                print("FAIL  拿不到連結的位置（回報 \(result)）")
                return finish()
            }
            MainActor.assumeIsolated {
                let bounds = contentView.convert(contentView.bounds, to: nil)
                let point = NSPoint(x: bounds.minX + parts[0] + parts[2] / 2,
                                    y: bounds.maxY - parts[1] - parts[3] / 2)
                sendMouse(.leftMouseDown, at: point, in: window)
                sendMouse(.leftMouseUp, at: point, in: window)
            }

            // 先確認「事件真的到了頁面」，再看有沒有開分頁。
            // 沒有這一問，「點不到連結」與「popup 被攔」在輸出上長得一模一樣
            // （兩者都是「沒有新分頁」），而它們要查的地方完全不同。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                MainActor.assumeIsolated {
                    surface.debugProbe("String(window.__clicks||0)") { clicks in
                        print("  [probe] 頁面收到的點擊次數 = \(clicks)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            MainActor.assumeIsolated {
                                let tabs = controller.debugTabs
                                check(tabs.count == tabsBefore + 1,
                                      "點 `target=\"_blank\"` 連結開了一個新分頁（\(tabsBefore) → \(tabs.count)）")
                                // 必須同時是「另一個 tab」**而且**網址對。
                                // 只看網址不夠：處理被關掉的時候，連結會在
                                // 原分頁就地導航，於是「最後一個 tab 的網址」
                                // 照樣等於目標網址 —— 控制組實驗就是這樣
                                // PASS 給我看的（第二個假斷言）。
                                check(tabs.last?.id != originTab?.id
                                        && tabs.last?.url == popupTargetURL.absoluteString,
                                      "新分頁是新的 tab，載入連結的目標網址（\(popupTargetURL.lastPathComponent)）")
                                // 原分頁不可以被導航走 —— 這是「開新分頁」與
                                // 「在同一頁換網址」的分界線。
                                let stillThere = tabs.first(where: { $0.id == originTab?.id })
                                check(stillThere?.url == originBefore,
                                      "原本那一頁仍然在原網址（沒有被換掉）")
                                finish()
                            }
                        }
                    }
                }
            }
        }
    }

    /// 送一個真的滑鼠事件給視窗（與 `InputDiagnostics` 用同一套方法）。
    private static func sendMouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) {
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseDown ? 1 : 0
        ) else {
            print("FAIL  建立 \(type) 事件失敗")
            return
        }
        window.sendEvent(event)
    }

    // MARK: - 測試頁

    /// 新視窗連結指向這個檔案。**刻意與 `targetPageURL` 不同**：
    /// 若兩者相同，前面「右鍵選單」那一步已經開了一個同網址的分頁，
    /// 「新分頁的網址對不對」就會靠巧合通過 —— 控制組實驗就是這樣揭穿的
    /// （把處理關掉它照樣 PASS）。斷言要能分辨「做了」與「沒做」。
    private static var popupTargetURL: URL {
        Bundle.main.url(forResource: "selftest", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-no-popup-target.html")
    }

    private static var testPageURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("scope-popup-test.html")
    }

    private static func writeTestPage() {
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>Popup test</title>
        <a id="new" target="_blank" href="\(popupTargetURL.absoluteString)"
           onclick="window.__clicks=(window.__clicks||0)+1">open in new window</a>
        """
        try? html.write(to: testPageURL, atomically: true, encoding: .utf8)
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS" : "結果：FAIL（\(failures) 項）")
        if ProcessInfo.processInfo.environment["SCOPE_POPUP_QUIT"] != nil {
            NSApp.terminate(nil)
        }
    }
}
