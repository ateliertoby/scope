import AppKit
import Browser
import CEFContent
import Content

/// 拖放診斷：頁面（Chromium 的拖放目標）、分頁列、分頁拖出成新視窗。
/// 用法：`SCOPE_DRAG_TEST=4 ./build/Scope.app/Contents/MacOS/Scope`
/// 合成拖放驗不到真正的滑鼠拖曳與 ESC，那兩項仍要人手確認。
@MainActor
enum DragDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0

    private static let pageOne: URL = tempPage("scope-drag-one.html", title: "Drag One")
    private static let pageTwo: URL = tempPage("scope-drag-two.html", title: "Drag Two")
    private static let pageThree: URL = tempPage("scope-drag-three.html", title: "Drag Three")
    /// 控制組的頁面，與其他測試頁不同，免得誤認上一次的結果。
    private static let pageControl: URL = tempPage("scope-drag-control.html", title: "Drag Control")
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

    /// `<input type=file>` 鋪滿整頁，放手點在視圖中心就一定落在 input 上。
    /// 驗收：`change` 之後的 `document.title`，以及直接讀 `input.files`。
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

    /// 真的存在的小檔案（PNG magic bytes）。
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

        // 容器不可以登記那些型別，否則會蓋在 Chromium 的視圖之上把 drop 吃掉。
        let container = controller.debugContentContainer.registeredDraggedTypes
        check(container.isEmpty,
              "內容容器沒有登記任何拖放型別（不與引擎搶 drop，現在 \(container.map(\.rawValue))）")

        guard let cefView = controller.debugActiveCEFSurface?.debugContentResponderView else {
            check(false, "目前分頁有 CEF 的視圖")
            return stepExternalURL()
        }
        // 拖放目標是 `GetWindowHandle()` 裡面的 `WebContentsViewCocoa`，不是最外層。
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

    private static func stepExternalURL() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip

        // 只有一個分頁時「分頁數不變」永遠成立，所以前提要另外寫出來。
        // 不斷言 about:blank：newtab.html 載入完成後網址會變成 file://，視乎時序。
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

    private static func stepSecondURL() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip
        let before = controller.debugTabs.count
        // 記下舊的 active id：拖放沒有發生時 `last.isActive` 也會是 true。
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

    private static func stepRejections() {
        guard let controller else { return finish() }
        let strip = controller.debugTabStrip
        let before = controller.debugTabs.count

        let refused = dropOnStrip(strip, pasteboard: pasteboard(text: "javascript:alert(1)"))
        check(!refused, "javascript: 被拒絕（拖到分頁列不會開頁）")
        check(controller.debugTabs.count == before,
              "javascript: 沒有開分頁（現在 \(controller.debugTabs.count)）")
        check(strip.lastDropRejection != nil,
              "拒絕的原因有記錄下來（現在「\(strip.lastDropRejection ?? "nil")」）")

        // 普通文字不是網址，不應該開搜尋頁。
        let textRefused = dropOnStrip(strip, pasteboard: pasteboard(text: "hello world"))
        check(!textRefused, "普通文字被拒絕（不會變成搜尋頁）")
        check(controller.debugTabs.count == before, "普通文字沒有開分頁")

        stepTextAndFile()
    }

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

    /// 拖出視窗的對照組，先驗「不應該開」的情況：永遠開新視窗的實作只有這裡會紅。
    private static func stepDragOutControls() {
        guard let controller, let window = controller.window else { return finish() }
        let strip = controller.debugTabStrip
        guard let tab = controller.debugTabs.first(where: { $0.isActive }) else {
            check(false, "有一個 active 分頁可以拖")
            return finish()
        }
        let windowsBefore = WindowManager.shared.windowCount

        // (a) 放手在視窗內：AppKit 也會給空 operation，但這不是拖出。
        let inside = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        strip.debugEndDragOut(tab.id, at: window.convertPoint(toScreen: inside))
        check(WindowManager.shared.windowCount == windowsBefore,
              "對照：放手在視窗內不會開新視窗（現在 \(WindowManager.shared.windowCount)）")
        check(controller.debugTabs.contains(where: { $0.id == tab.id }),
              "對照：放手在視窗內，分頁仍然在")
        check(controller.lastDragOutDecision == "放手在視窗內",
              "對照：判定理由是「放手在視窗內」（現在「\(controller.lastDragOutDecision ?? "nil")」）")

        // (b) 取消（ESC）：自動化按不住滑鼠鍵，用覆寫開關走同一條判定。
        controller.debugDragCancelledOverride = true
        strip.debugEndDragOut(tab.id, at: outsidePointAnywhere() ?? NSPoint(x: 0, y: 0))
        check(WindowManager.shared.windowCount == windowsBefore,
              "對照：取消拖曳不會開新視窗（現在 \(WindowManager.shared.windowCount)）")
        check(controller.debugTabs.contains(where: { $0.id == tab.id }), "對照：取消之後分頁仍然在")
        controller.debugDragCancelledOverride = nil

        stepDragOut()
    }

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

        // 前提：放手點真的在所有視窗之外，否則「有開新視窗」證明不了任何事。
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

        // 新視窗沒有 back/forward 歷史，這是已知的取捨。
        check(secondary.debugNavigationState.canGoBack == false,
              "拖出：新分頁沒有上一頁（歷史不保留，選項 A 的代價）")

        // 會話資料庫只有 primary 讀寫，否則兩個視窗會互相覆蓋。
        // 斷言「是不是主人」：`SCOPE_SESSION_OFF=1` 之下「沒有開資料庫」永遠為真。
        check(controller.debugIsSessionOwner, "主視窗是會話的主人")
        check(!secondary.debugIsSessionOwner, "拖出：新視窗不是會話的主人（不讀寫 session.db）")

        stepPageDrop()
    }

    /// 把合成的 `NSDraggingInfo` 照 AppKit 次序（enter → update → prepare → perform）交給 Chromium 的視圖。
    /// 先拖網址做控制組：它不會動，就只可以報「探針無效」，不可以報「不支援檔案拖放」。
    private static func stepPageDrop() {
        guard let controller else { return finish() }
        controller.openNewTab(url: pageDrop)
        after(1.2) { dropURLControl() }
    }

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
                // 這代表探針無效，不代表 CEF 不支援。
                print("注意：合成拖放沒有到達 renderer，檔案那一項不下結論")
                return stepFileRefusedOrNot()
            }
            stepFileRefusedOrNot()
        }
    }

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
                // 兩條證據都要：`document.title` 證明 `change` 事件觸發了，`input.files` 證明 DOM 真的有檔案。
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

    /// 把最後一個分頁拖走：primary 會關窗，之後 Dock 圖示必須開得回視窗。
    private static func stepLastTab() {
        guard let controller, controller.window != nil else { return finish() }
        let strip = controller.debugTabStrip

        // 保留 active 那一個，避免觸發焦點轉移。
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

        // 先斷言判定，才斷言後果：否則放手點落在新視窗內會被誤讀成功能壞了。
        check(controller.lastDragOutDecision == "新視窗",
              "最後一個分頁：判定是「新視窗」（現在「\(controller.lastDragOutDecision ?? "nil")」）")
        check(controller.debugTabs.isEmpty,
              "最後一個分頁：拖出之後 primary 沒有分頁（現在 \(controller.debugTabs.count)）")

        // `performClose` 之後 `isVisible` 不會即時改變。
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

    /// 對目前分頁的 Chromium 視圖走一次完整的放置協定，回傳 `performDragOperation` 的結果。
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
            // 與 Finder 一樣放兩條：`public.file-url` 與舊的 `NSFilenamesPboardType`。
            board.setString(file.absoluteString, forType: .fileURL)
            board.setPropertyList([file.path],
                                  forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        }

        // `draggingLocation` 用視窗座標。
        let center = NSPoint(x: target.bounds.midX, y: target.bounds.midY)
        let location = target.convert(center, to: nil)
        let info = FakeDraggingInfo(pasteboard: board, location: location, source: nil, operationMask: .copy)

        let entered = target.draggingEntered(info)
        _ = target.draggingUpdated(info)
        guard !entered.isEmpty else { return false }
        guard target.prepareForDragOperation(info) else { return false }
        return target.performDragOperation(info)
    }

    /// 用 `Timer` 而不是 `DispatchQueue.main.asyncAfter`：
    /// 訊息泵是 `CefRunMessageLoop()`，不保證抽 main dispatch queue。
    private static func after(_ seconds: TimeInterval, _ body: @escaping () -> Void) {
        // `Timer` 的 block 是 `@Sendable`；它一定在 main run loop 執行，所以 unchecked 成立。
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

    private static func dropOnStrip(_ strip: TabStripView, pasteboard: NSPasteboard) -> Bool {
        guard let window = strip.window else { return false }
        let location = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        let info = FakeDraggingInfo(pasteboard: pasteboard,
                                    location: location,
                                    source: nil,
                                    operationMask: .copy)
        // 三步都走，才驗得到「有加號但放手沒有反應」。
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
        // 每次用新的 pasteboard，不可以清掉使用者的剪貼簿。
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

    /// 找一個在所有 Scope 視窗之外的螢幕座標。
    /// 不可以寫死：新視窗就開在上次的放手點附近，同一個點第二次會落在它裡面。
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
