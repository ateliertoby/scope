import AppKit
import Browser
import CEFContent
import Foundation

/// 新視窗連結（`OnBeforePopup`）與右鍵選單的動作通道。
/// 用法：`SCOPE_POPUP_TEST=2 ./build/Scope.app/Contents/MacOS/Scope`（引擎啟動後等幾秒）
@MainActor
enum PopupDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0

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

        // --- 選單的決定與執行（同步）---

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
        // 命令 id 必須與 Swift 宣告的一致，否則會觸發別的動作。
        check(linkItems.first?["command"] as? Int == 26501,
              "命令 id 是 26501（CEF user 區間）")

        let before = controller.debugTabs.count
        let acted = surface.debugPerformContextMenuCommand(26501, link: linkURL, image: nil)
        check(acted, "「在新分頁開啟連結」回報已處理")
        check(controller.debugTabs.count == before + 1, "選單命令真的開了一個新分頁")
        check(controller.debugTabs.last?.url == linkURL.absoluteString,
              "新分頁的網址就是右鍵那一條連結")

        // --- 頁面自己開新視窗（經過 CEF）---

        // 要先 activate：視窗不是 key 時，滑鼠事件不會傳給網頁內容。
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

        // 用真的滑鼠事件：`element.click()` 沒有使用者手勢，
        // 會在 `OnBeforePopup` 之前就被 popup blocker 攔下。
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

            // 先確認事件到了頁面，才分得出「點不到連結」與「popup 被攔」。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                MainActor.assumeIsolated {
                    surface.debugProbe("String(window.__clicks||0)") { clicks in
                        print("  [probe] 頁面收到的點擊次數 = \(clicks)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            MainActor.assumeIsolated {
                                let tabs = controller.debugTabs
                                check(tabs.count == tabsBefore + 1,
                                      "點 `target=\"_blank\"` 連結開了一個新分頁（\(tabsBefore) → \(tabs.count)）")
                                // 只看網址不夠：連結在原分頁就地導航時，網址一樣會對。
                                check(tabs.last?.id != originTab?.id
                                        && tabs.last?.url == popupTargetURL.absoluteString,
                                      "新分頁是新的 tab，載入連結的目標網址（\(popupTargetURL.lastPathComponent)）")
                                // 原分頁不可以被導航走。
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

    /// 刻意與 `targetPageURL` 不同，否則「右鍵選單」那一步開的分頁會令斷言靠巧合通過。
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
