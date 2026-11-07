import AppKit
import Browser
import CEFContent
import Content

/// C6 的驗收台：拖放。
///
/// 用法：`SCOPE_DRAG_TEST=4 ./build/Scope.app/Contents/MacOS/Scope`
///
/// 這一節要驗的三件事，各自能驗到甚麼程度要講清楚：
///
/// 1. **檔案／網址拖到頁面**（file input、導航目前分頁）——**不是我們的程式碼**。
///    拖放目標是 Chromium 自己的 `WebContentsViewCocoa`（實測它的型別清單），
///    所以我們驗的是「它在、而且登記了 `public.file-url` 與 `public.url`」，
///    再加上「我們**沒有**在容器上登記同樣的型別把它偷走」。真拖一下仍然
///    要人手做一次，這是誠實的分界。
/// 2. **網址／檔案拖到分頁列** → 開分頁。這是我們的程式碼，用假的
///    `NSDraggingInfo` 逐條驗（含拒絕的情況與拒絕的原因）。
/// 3. **分頁拖出成新視窗** → 真的開一個視窗（`WindowManager`），載入同一網址，
///    關掉原分頁。三個對照：放手在視窗內、取消（ESC）、以及新視窗不碰會話資料庫。
@MainActor
enum DragDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0

    private static let pageOne: URL = tempPage("scope-drag-one.html", title: "Drag One")
    private static let pageTwo: URL = tempPage("scope-drag-two.html", title: "Drag Two")
    private static let pageThree: URL = tempPage("scope-drag-three.html", title: "Drag Three")
    /// 控制組要導航過去的頁（與前面幾個不同，免得上一次的結果被當成這一次的）。
    private static let pageControl: URL = tempPage("scope-drag-control.html", title: "Drag Control")
    /// 整頁都是 `<input type=file>` 的頁：放手點就一定落在 input 上面。
    private static let pageDrop: URL = tempDropPage()
    private static let dropFile: URL = tempDropFile()

    static func scheduleIfRequested() {
        guard let delay = ProcessInfo.processInfo.environment["SCOPE_DRAG_TEST"].flatMap(Double.init) else {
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

    private static func tempPage(_ name: String, title: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>\(title)</title>
        <body style="font: 16px -apple-system"><p>\(title)</p>
        <input type="file" id="f">
        </body>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 一個輸入框鋪滿整頁的頁面。放手點在視圖中心，就一定在 input 上 ——
    /// 否則「拖到頁面」與「拖到 input」會分不清，而兩者的行為不同。
    ///
    /// 驗收靠兩條路：`change` 之後把檔名寫進 `document.title`（頁面自己講的），
    /// 以及 `debugProbe` 直接讀 `input.files`（真相）。
    private static func tempDropPage() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scope-drag-drop.html")
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>Drag Drop Target</title>
        <style>html,body{margin:0;height:100%}#f{position:fixed;inset:0;width:100%;height:100%;opacity:0.02}</style>
        <input type="file" id="f">
        <script>
          const f = document.getElementById('f');
          f.addEventListener('change', () => {
            document.title = 'DROP-OK ' + (f.files.length ? f.files[0].name : 'NONE');
          });
          f.addEventListener('drop', () => { document.title = 'DROP-EVENT'; });
        </script>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 一個真的存在的小檔案。用 PNG 的 magic bytes：Finder 拖的是真檔案，
    /// 不是一個只有名字的路徑。
    private static func tempDropFile() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scope-drop.png")
        let bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        try? Data(bytes).write(to: url)
        return url
    }

    // MARK: - 流程

    private static func start() {
        guard let controller = NSApp.windows
            .compactMap({ $0.windowController as? BrowserWindowController })
            .first else {
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller
        stepRegistration()
    }

    /// 1. 誰是放置目標。
    private static func stepRegistration() {
        guard let controller else { return finish() }

        let strip = Set(controller.debugTabStrip.registeredDraggedTypes.map(\.rawValue))
        let needed: Set<String> = [
            NSPasteboard.PasteboardType.URL.rawValue,
            NSPasteboard.PasteboardType.fileURL.rawValue,
            NSPasteboard.PasteboardType.string.rawValue,
        ]
        check(needed.isSubset(of: strip),
              "分頁列登記了 url／file-url／純文字（現在 \(strip.sorted())）")

        // 反面：容器**不可以**登記那些型別。登記了就會蓋在 Chromium 的視圖
        // 之上把 drop 吃掉，症狀是「拖檔案到頁面完全沒有反應」。
        let container = controller.debugContentContainer.registeredDraggedTypes
        check(container.isEmpty,
              "內容容器沒有登記任何拖放型別（不與引擎搶 drop，現在 \(container.map(\.rawValue))）")

        guard let cefView = controller.debugActiveCEFSurface?.debugContentResponderView else {
            check(false, "目前分頁有 CEF 的視圖")
            return stepExternalURL()
        }
        // Chromium 的拖放目標不是 `GetWindowHandle()` 那一層，而是它裡面的
        // `WebContentsViewCocoa`。只看第一層會得到「引擎不接受任何拖放」
        // 的錯誤結論（第一版就是這樣）。
        let target = firstDescendant(of: cefView) { view in
            String(describing: type(of: view)).contains("WebContentsView")
        }
        check(target != nil, "找得到 Chromium 的放置目標（WebContentsViewCocoa）")
        if let target {
            let types = Set(target.registeredDraggedTypes.map(\.rawValue))
            let engineNeeds: Set<String> = [
                NSPasteboard.PasteboardType.fileURL.rawValue,
                NSPasteboard.PasteboardType.URL.rawValue,
                NSPasteboard.PasteboardType.string.rawValue,
            ]
            check(engineNeeds.isSubset(of: types),
                  "引擎自己接了檔案與網址的拖放（現在 \(types.sorted())）")
        }
        stepExternalURL()
    }

    /// 2. 由外面拖一條網址到分頁列。
    private static func stepExternalURL() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip

        // 只有一個未動過的空白分頁 → 與「系統開啟網址」同一條政策：換掉它。
        //
        // 前提要寫出來：只有一個分頁時，「分頁數不變」在任何情況下都成立
        // （拖放完全沒有發生也是 1 → 1）。第一版就是這樣，把功能改壞之後
        // 這一條仍然 PASS —— 一條永遠為真的斷言會令旁邊那幾條紅的看起來
        // 像「只錯了一半」。
        //
        // 只斷言「1 個」而不斷言「是 about:blank」：新分頁的網址在
        // newtab.html 載入完成之後會變成那個 file://，視乎時序 —— 拿它做
        // 前提會變成一條間歇性紅的斷言。網址只印出來做紀錄。
        let before = controller.debugTabs.count
        check(before == 1,
              "前提：開始時只有一個分頁（現在 \(before) 個，"
              + "網址 \(controller.debugTabs.first?.url ?? "nil")）")
        let accepted = dropOnStrip(strip,
                                   pasteboard: pasteboard(url: pageOne.absoluteString))
        check(accepted, "外部網址：分頁列接受了這一下拖放")
        check(controller.debugTabs.count == before,
              "外部網址：唯一的空白分頁被換掉，沒有多一個空白頁（現在 \(controller.debugTabs.count)）")
        check(!controller.debugTabs.contains(where: { $0.url == "about:blank" }),
              "外部網址：沒有留下 about:blank")
        check(controller.debugTabs.first?.url == pageOne.absoluteString,
              "外部網址：那一個分頁就是拖進來的網址（現在 \(controller.debugTabs.first?.url ?? "nil")）")
        check(controller.debugTabs.first?.isActive == true, "外部網址：它取得焦點")

        stepSecondURL()
    }

    /// 3. 第二條網址 → 開新分頁（不是再換掉一個）。
    private static func stepSecondURL() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip
        let before = controller.debugTabs.count
        // 記下舊的 active：拖放完全沒有發生時，`last.isActive` 也會是 true
        // （那一個分頁本來就是 active），所以要比對 id 而不是只比 isActive。
        let previousActiveID = controller.debugTabs.first(where: { $0.isActive })?.id

        let accepted = dropOnStrip(strip, pasteboard: pasteboard(url: pageTwo.absoluteString))
        check(accepted, "第二條網址：接受了")
        check(controller.debugTabs.count == before + 1,
              "第二條網址：多了一個分頁（現在 \(controller.debugTabs.count)，之前 \(before)）")
        check(controller.debugTabs.last?.url == pageTwo.absoluteString,
              "第二條網址：新分頁的網址正確（現在 \(controller.debugTabs.last?.url ?? "nil")）")
        check(controller.debugTabs.last?.id != previousActiveID,
              "第二條網址：最後一個分頁是新的那一個（不是原本 active 的那個）")
        check(controller.debugTabs.last?.isActive == true, "第二條網址：新分頁取得焦點")

        stepRejections()
    }

    /// 4. 兩種應該被拒絕的拖放（連同「為甚麼」）。
    private static func stepRejections() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip
        let before = controller.debugTabs.count

        // `javascript:` 是一個攻擊面，不是方便功能（與 C5 的同一條白名單）。
        let refused = dropOnStrip(strip, pasteboard: pasteboard(text: "javascript:alert(1)"))
        check(!refused, "javascript: 被拒絕（拖到分頁列不會開頁）")
        check(controller.debugTabs.count == before,
              "javascript: 沒有開分頁（現在 \(controller.debugTabs.count)）")
        check(strip.lastDropRejection != nil,
              "拒絕的原因有記錄下來（現在「\(strip.lastDropRejection ?? "nil")」）")

        // 一段普通文字不是網址。拖到分頁列就開一個搜尋頁，是那種
        // 「試過一次就再也不敢拖」的行為。
        let textRefused = dropOnStrip(strip, pasteboard: pasteboard(text: "hello world"))
        check(!textRefused, "普通文字被拒絕（不會變成搜尋頁）")
        check(controller.debugTabs.count == before, "普通文字沒有開分頁")

        stepTextAndFile()
    }

    /// 5. 「看起來就是網址」的文字與檔案。
    private static func stepTextAndFile() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip
        var before = controller.debugTabs.count

        let textAccepted = dropOnStrip(strip, pasteboard: pasteboard(text: "example.com/dragged"))
        check(textAccepted, "像網址的文字：接受了")
        check(controller.debugTabs.count == before + 1, "像網址的文字：開了一個分頁")
        check(controller.debugTabs.last?.url == "https://example.com/dragged",
              "像網址的文字補上了 https（現在 \(controller.debugTabs.last?.url ?? "nil")）")

        before = controller.debugTabs.count
        // Finder 拖檔案時同時有 `public.file-url` 與一條路徑文字。
        let fileAccepted = dropOnStrip(strip,
                                       pasteboard: pasteboard(file: pageThree, text: pageThree.path))
        check(fileAccepted, "檔案：接受了")
        check(controller.debugTabs.count == before + 1, "檔案：開了一個分頁")
        check(controller.debugTabs.last?.url == pageThree.absoluteString,
              "檔案：分頁是那個 file:// 網址（現在 \(controller.debugTabs.last?.url ?? "nil")）")

        stepDragOutControls()
    }

    /// 6. 拖出視窗的**對照組**（先驗「不應該開」的那些）。
    ///
    /// 次序刻意：先做對照組。一個「永遠開新視窗」的實作會令正面測試全綠，
    /// 只有對照組會紅。
    private static func stepDragOutControls() {
        guard let controller, let window = controller.window else { return finish() }
        let strip = controller.debugTabStrip
        guard let tab = controller.debugTabs.first(where: { $0.isActive }) else {
            check(false, "有一個 active 分頁可以拖")
            return finish()
        }
        let windowsBefore = WindowManager.shared.windowCount

        // (a) 放手在視窗內 —— AppKit 也會給空 operation，但這不是拖出。
        let inside = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        strip.debugEndDragOut(tab.id, at: window.convertPoint(toScreen: inside))
        check(WindowManager.shared.windowCount == windowsBefore,
              "對照：放手在視窗內不會開新視窗（現在 \(WindowManager.shared.windowCount)）")
        check(controller.debugTabs.contains(where: { $0.id == tab.id }),
              "對照：放手在視窗內，分頁仍然在")
        check(controller.lastDragOutDecision == "放手在視窗內",
              "對照：判定理由是「放手在視窗內」（現在「\(controller.lastDragOutDecision ?? "nil")」）")

        // (b) 取消（ESC）。真正按住滑鼠鍵在自動化裡做不到，所以用覆寫開關
        //     走同一條判定；AppKit 那一層（ESC 真的結束拖曳）要人手確認。
        controller.debugDragCancelledOverride = true
        strip.debugEndDragOut(tab.id, at: outsidePointAnywhere() ?? NSPoint(x: 0, y: 0))
        check(WindowManager.shared.windowCount == windowsBefore,
              "對照：取消拖曳不會開新視窗（現在 \(WindowManager.shared.windowCount)）")
        check(controller.debugTabs.contains(where: { $0.id == tab.id }), "對照：取消之後分頁仍然在")
        controller.debugDragCancelledOverride = nil

        stepDragOut()
    }

    /// 7. 真的拖出去。
    private static func stepDragOut() {
        guard let controller, controller.window != nil else { return finish() }
        let strip = controller.debugTabStrip
        guard let tab = controller.debugTabs.first(where: { $0.isActive }) else {
            check(false, "有一個 active 分頁可以拖出")
            return finish()
        }
        let sourceCount = controller.debugTabs.count
        let windowsBefore = WindowManager.shared.windowCount
        guard let point = outsidePointAnywhere() else {
            check(false, "前提：找得到一個在所有視窗之外的放手點（視窗佔滿了螢幕？）")
            return finish()
        }

        // 前提檢查：放手點真的在所有視窗之外。若這一條紅，後面的
        // 「有開新視窗」就算 PASS 也證明不了任何事。
        check(true, "前提：放手點 (\(Int(point.x)), \(Int(point.y))) 在所有視窗之外")

        strip.debugEndDragOut(tab.id, at: point)

        check(WindowManager.shared.windowCount == windowsBefore + 1,
              "拖出：多了一個視窗（現在 \(WindowManager.shared.windowCount)，之前 \(windowsBefore)）")
        check(controller.lastDragOutDecision == "新視窗",
              "拖出：判定理由是「新視窗」（現在「\(controller.lastDragOutDecision ?? "nil")」）")
        check(!controller.debugTabs.contains(where: { $0.id == tab.id }),
              "拖出：原本那個分頁已經關掉")
        check(controller.debugTabs.count == sourceCount - 1,
              "拖出：來源視窗少了一個分頁（現在 \(controller.debugTabs.count)，之前 \(sourceCount)）")

        guard let secondary = controllers().first(where: { $0 !== controller }) else {
            check(false, "找得到新視窗的 controller")
            return finish()
        }
        check(secondary.debugTabs.count == 1,
              "拖出：新視窗只有一個分頁（現在 \(secondary.debugTabs.count)）")
        check(secondary.debugTabs.first?.url == tab.url,
              "拖出：新視窗載入同一個網址（現在 \(secondary.debugTabs.first?.url ?? "nil")，"
              + "期望 \(tab.url)）")

        // 新視窗沒有 back/forward 歷史 —— 這是選項 A 的代價，寫成斷言
        // 才不會有一天有人「順手」假裝保留了它。
        check(secondary.debugNavigationState.canGoBack == false,
              "拖出：新分頁沒有上一頁（歷史不保留，選項 A 的代價）")

        // 會話資料庫只有 primary 讀寫。secondary 若也寫，兩個視窗會互相覆蓋，
        // 而使用者下次啟動會少一批分頁。
        //
        // 斷言「是不是主人」而不是「資料庫裡有幾行」：這一支診斷自己跑在
        // `SCOPE_SESSION_OFF=1` 之下，所以在這裡「沒有開資料庫」對所有視窗
        // 都成立 —— 那種斷言永遠為真，等於沒有測到東西（C4 踩過一次
        // 「空集合上的真」）。
        check(controller.debugIsSessionOwner, "主視窗是會話的主人")
        check(!secondary.debugIsSessionOwner, "拖出：新視窗不是會話的主人（不讀寫 session.db）")

        stepPageDrop()
    }

    /// 8. 把拖放**真的送進引擎**（Chromium 的 `WebContentsViewCocoa`）。
    ///
    /// 這一步是計劃寫的「先驗」：檔案拖到 `<input type=file>` 到底是不是
    /// CEF 已經做好、我們甚麼都不用寫？做法是照 AppKit 的次序
    /// （enter → update → prepare → perform）把一個合成的 `NSDraggingInfo`
    /// 交給 Chromium 自己的視圖 —— 那就是真拖放會經過的那一段。
    ///
    /// **為甚麼要先做控制組**：合成拖放沒有真的 `NSDraggingSession`，
    /// 有可能整條路根本沒有到達 renderer。那時「檔案沒有進到 input」
    /// 會被誤讀成「CEF 不支援檔案拖放」—— 一個完全錯誤的結論。
    /// 所以先拖一條網址：Chromium 對「拖網址到頁面」的預設行為是在**同一個
    /// 分頁導航。控制組會動，才證明這條合成路徑是通的；不會動，後面的
    /// 檔案測試就只可以報「探針無效」，不可以報「不支援」。
    private static func stepPageDrop() {
        guard let controller else { return finish() }
        controller.openNewTab(url: pageDrop)
        after(1.2) { dropURLControl() }
    }

    /// 控制組：拖一條網址到頁面 → 同一個分頁導航。
    private static func dropURLControl() {
        guard let controller else { return finish() }
        let url = pageControl.absoluteString
        let performed = dropOnPage(url: url, file: nil)
        check(performed, "引擎：頁面視圖接受了這一下拖放（performDragOperation 回 true）")

        after(1.5) {
            guard let tab = controller.debugTabs.first(where: { $0.isActive }) else {
                check(false, "控制組：找得到 active 分頁")
                return finish()
            }
            let navigated = tab.url == url
            check(navigated,
                  "控制組：拖一條網址到頁面 → 同一個分頁導航（現在 \(tab.url)，期望 \(url)）")
            guard navigated else {
                // 合成拖放沒有到達引擎。**這一條不是「CEF 不支援」**，
                // 是「這個探針無效」—— 兩者的分別決定我們要不要自己寫實作。
                print("注意：合成拖放沒有到達 renderer，檔案那一項不下結論")
                return stepFileRefusedOrNot()
            }
            stepFileRefusedOrNot()
        }
    }

    /// 檔案拖到 `<input type=file>`：CEF 有沒有把它交給頁面？
    private static func stepFileRefusedOrNot() {
        guard let controller else { return finish() }
        controller.openNewTab(url: pageDrop)
        after(1.2) {
            let performed = dropOnPage(url: nil, file: dropFile)
            check(performed, "檔案：頁面視圖接受了這一下拖放")

            after(2.0) {
                guard let tab = controller.debugTabs.first(where: { $0.isActive }) else {
                    check(false, "檔案：找得到 active 分頁")
                    return finish()
                }
                // 兩條證據，分別代表「頁面有反應」與「DOM 真的有檔案」：
                //
                // 1. 頁面的 `change` handler 把檔名寫進 `document.title` ——
                //    這是頁面自己說出來的（經 CEF 的 `didChangeTitle`）。
                // 2. `debugProbe` 直接讀 `input.files` —— 這是真相。
                //    只有 1 會把「頁面自己印了一句話」當成「檔案到了」；
                //    只有 2 就看不到**事件真的觸發了**。兩者都要。
                let expected = "DROP-OK \(dropFile.lastPathComponent)"
                check(tab.title == expected,
                      "檔案：頁面的 file input 收到檔案（標題現在「\(tab.title)」，期望「\(expected)」）")

                guard let surface = controller.debugActiveCEFSurface else {
                    check(false, "檔案：目前分頁有 CEF surface")
                    return stepLastTab()
                }
                let expression = "(() => { const f = document.getElementById('f');"
                    + " return (f && f.files.length) ? f.files[0].name : 'NONE'; })()"
                surface.debugProbe(expression) { result in
                    let name = result.trimmingCharacters(in: .whitespacesAndNewlines)
                    check(name == dropFile.lastPathComponent,
                          "檔案：DOM 裡 input.files[0].name 就是那個檔案（現在「\(name)」）")
                    stepLastTab()
                }
            }
        }
    }

    /// 9. 把**最後一個**分頁拖走。
    ///
    /// 這一條不在計劃的退出條件裡，但它是最容易漏、後果最差的一條：
    /// primary 變成 0 個分頁 → 關窗 → app 沒有視窗。Safari 這時會關窗，
    /// 而 Dock 圖示再按一下會開一個新視窗。我們要確認那一下真的開得回來 ——
    /// 否則使用者會有一個「活著但沒有視窗、也沒有任何選單可以救」的 app
    /// （⌘T 需要視窗的 responder chain）。
    private static func stepLastTab() {
        guard let controller, controller.window != nil else { return finish() }
        let strip = controller.debugTabStrip

        // 收成一個分頁。保留 active 那一個：關掉 active 會觸發焦點轉移，
        // 那是另一條路徑（C3 驗過），這一節不需要它。
        while controller.debugTabs.count > 1 {
            if let victim = controller.debugTabs.first(where: { !$0.isActive }) {
                controller.debugCloseTab(index: victim.index)
            } else {
                break
            }
        }
        guard let last = controller.debugTabs.first else {
            check(false, "前提：剩一個分頁可以拖出")
            return finish()
        }
        check(controller.debugTabs.count == 1, "前提：primary 只剩一個分頁（現在 \(controller.debugTabs.count)）")

        let windowsBefore = WindowManager.shared.windowCount
        guard let point = outsidePointAnywhere() else {
            check(false, "前提：找得到一個在所有視窗之外的放手點")
            return finish()
        }
        check(true, "前提：放手點 (\(Int(point.x)), \(Int(point.y))) 在所有視窗之外（現在有 "
              + "\(WindowManager.shared.windowFrames.count) 個視窗）")
        strip.debugEndDragOut(last.id, at: point)

        // 先斷言判定，才斷言後果：拖出被拒時「primary 仍然有一個分頁」
        // 會以「功能壞了」的樣子出現，而真正的原因是放手點落在一個
        // 新開的視窗裡面（第一版就是這樣）。
        check(controller.lastDragOutDecision == "新視窗",
              "最後一個分頁：判定是「新視窗」（現在「\(controller.lastDragOutDecision ?? "nil")」）")
        check(controller.debugTabs.isEmpty,
              "最後一個分頁：拖出之後 primary 沒有分頁（現在 \(controller.debugTabs.count)）")

        // 關窗不是即時的（`performClose` 之後才 flip `isVisible`）。
        after(0.8) {
            check(WindowManager.shared.windowCount == windowsBefore,
                  "最後一個分頁：新視窗接手，沒有多出一個空視窗（現在 \(WindowManager.shared.windowCount)，"
                  + "之前 \(windowsBefore)）")
            check(controller.window?.isVisible == false,
                  "最後一個分頁：primary 的視窗已關（現在 \(controller.window?.isVisible == true ? "仍然可見" : "已關")）")

            WindowManager.shared.showPrimary()
            after(0.5) {
                check(controller.debugTabs.count == 1,
                      "Dock 再開：primary 補回一個分頁（現在 \(controller.debugTabs.count)）")
                check(controller.window?.isVisible == true, "Dock 再開：視窗回來了")
                finish()
            }
        }
    }

    // MARK: - 把拖放送進引擎

    /// 對目前分頁的 Chromium 視圖走一次完整的放置協定。回傳 `performDragOperation` 的結果。
    private static func dropOnPage(url: String?, file: URL?) -> Bool {
        guard let controller,
              let cefView = controller.debugActiveCEFSurface?.debugContentResponderView,
              let target = firstDescendant(of: cefView, where: {
                  String(describing: type(of: $0)).contains("WebContentsView")
              })
        else {
            check(false, "找得到 Chromium 的放置目標")
            return false
        }

        let board = NSPasteboard(name: NSPasteboard.Name("app.scope.dragtest.page.\(UUID().uuidString)"))
        board.clearContents()
        if let url { board.setString(url, forType: .URL) }
        if let file {
            // 兩條都放：Chromium 的 `PopulateDropDataFromPasteboard` 兩條路都讀，
            // 而 Finder 真的拖檔案時也是兩條都有（`public.file-url` + 舊的
            // `NSFilenamesPboardType`）。只放一條會驗到一個不存在的場景。
            board.setString(file.absoluteString, forType: .fileURL)
            board.setPropertyList([file.path],
                                  forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        }

        // 座標：視圖中心換成視窗座標（`draggingLocation` 的慣例）。
        let center = NSPoint(x: target.bounds.midX, y: target.bounds.midY)
        let location = target.convert(center, to: nil)
        let info = FakeDraggingInfo(pasteboard: board, location: location, source: nil, operationMask: .copy)

        let entered = target.draggingEntered(info)
        _ = target.draggingUpdated(info)
        guard !entered.isEmpty else { return false }
        guard target.prepareForDragOperation(info) else { return false }
        return target.performDragOperation(info)
    }

    /// 用 Timer 等，不用 `DispatchQueue.main.asyncAfter`。
    ///
    /// 這個 app 的訊息泵是 `CefRunMessageLoop()`，不是 `NSApp.run()` ——
    /// 主 dispatch queue 的抽水時機沒有保證（C5 發現 6：`dispatch_async(main)`
    /// 有時永遠不執行）。`Timer` 走 run loop，是這裡唯一驗過會到的。
    private static func after(_ seconds: TimeInterval, _ body: @escaping () -> Void) {
        // 包一層 `@unchecked Sendable` 的盒子：`Timer` 的 block 是
        // `@Sendable`，而我們的 closure 捕捉的是 main-actor 的東西
        // （controller、static 狀態）。實際上它一定在 main run loop 執行
        // （下面的 `assumeIsolated` 就是這個意思），所以這個 unchecked 是
        // 「已經知道成立」而不是「不想處理」。
        final class Box: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let box = Box(body)
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { box.body() }
        }
    }

    // MARK: - 工具

    /// 送一次外部拖放到分頁列。回傳「有沒有被接受」。
    private static func dropOnStrip(_ strip: TabStripView, pasteboard: NSPasteboard) -> Bool {
        guard let window = strip.window else { return false }
        let location = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        let info = FakeDraggingInfo(pasteboard: pasteboard,
                                    location: location,
                                    source: nil,
                                    operationMask: .copy)
        // 真實次序：enter → prepare → perform。三步都走，才會驗到
        // 「有加號但放手沒有反應」那一類不一致。
        let entered = strip.draggingEntered(info)
        guard !entered.isEmpty else {
            _ = strip.prepareForDragOperation(info)
            return false
        }
        guard strip.prepareForDragOperation(info) else { return false }
        _ = window
        return strip.performDragOperation(info)
    }

    private static func pasteboard(url: String? = nil,
                                   file: URL? = nil,
                                   text: String? = nil) -> NSPasteboard {
        // 每次用一個新的 pasteboard：共用 `general` 會把使用者的剪貼簿清掉，
        // 而測試不應該有這種副作用。
        let board = NSPasteboard(name: NSPasteboard.Name("app.scope.dragtest.\(UUID().uuidString)"))
        board.clearContents()
        if let url { board.setString(url, forType: .URL) }
        if let file { board.setString(file.absoluteString, forType: .fileURL) }
        if let text { board.setString(text, forType: .string) }
        return board
    }

    private static func controllers() -> [BrowserWindowController] {
        NSApp.windows
            .filter(\.isVisible)
            .compactMap { $0.windowController as? BrowserWindowController }
    }

    /// 找一個**真的**在所有 Scope 視窗之外的螢幕座標。
    ///
    /// 不可以寫死「右上角」：拖出來的新視窗就放在放手點附近
    /// （`WindowManager.place` 會把它夾在螢幕內），所以第二次用同一個點時，
    /// 那個點已經在**新視窗裡面**了。症狀很陰險：判定正確地變成
    /// 「放手在視窗內」，而「沒有多出空視窗」那條斷言照樣 PASS（數量沒變），
    /// 於是看起來像「功能壞了」而不是「測試的假設過期了」。
    /// 2026-11-07 第一次跑「最後一個分頁」那一步就是這樣紅的。
    private static func outsidePointAnywhere() -> NSPoint? {
        let visible = NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let slop = TabDragOut.windowSlop
        let candidates = [
            NSPoint(x: visible.minX + 2, y: visible.minY + 2),
            NSPoint(x: visible.minX + 2, y: visible.maxY - 4),
            NSPoint(x: visible.maxX - 4, y: visible.minY + 2),
            NSPoint(x: visible.maxX - 4, y: visible.maxY - 4),
            NSPoint(x: visible.midX, y: visible.maxY - 4),
        ]
        let frames = WindowManager.shared.windowFrames
        return candidates.first { point in
            !frames.contains { $0.insetBy(dx: -slop, dy: -slop).contains(point) }
        }
    }

    private static func firstDescendant(of view: NSView,
                                        where predicate: (NSView) -> Bool) -> NSView? {
        if predicate(view) { return view }
        for subview in view.subviews {
            if let hit = firstDescendant(of: subview, where: predicate) { return hit }
        }
        return nil
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS" : "結果：FAIL（\(failures) 項）")
        if ProcessInfo.processInfo.environment["SCOPE_DRAG_QUIT"] != nil {
            NSApp.terminate(nil)
        }
    }
}
