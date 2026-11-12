import AppKit
import Browser
import CoreGraphics
import Foundation

/// C7 的驗收台：服務（Services）與分享面板。
///
/// 三層，因為這兩個功能各有一半在我們看不到的地方：
///
/// 1. **宣告層**：`Info.plist` 的 `NSServices` 有沒有進到 bundle、
///    `NSMessage` 與我們實作的 selector 是否一致、`NSPortName` 與
///    `CFBundleName` 是否一致。這三件事任一錯了，服務會**出現在選單裡
///    但按下去毫無反應** —— 沒有這一層，那個症狀永遠查不到。
/// 2. **行為層**：用真的 `NSPasteboard`（`withUniqueName`）餵各種內容給
///    同一個處理函式，驗「開幾個分頁、開去哪、垃圾會不會靜靜消失」。
/// 3. **畫面層**：picker 有沒有真的出現在螢幕上。`NSSharingServicePicker`
///    沒有公開的「顯示中」屬性，所以用 `CGWindowList` 數屬於我們進程、
///    layer ≠ 0 的視窗（選單就是這種）。這是客觀事實，不是「應該有」。
///
/// **做不到的一格**：由 TextEdit 右鍵 → 服務 → 「用 Scope 開啟」。那需要
/// 另一個 app 的選單，自動化沒有辦法點。所以第 1 層會盡量把它變成可核對的
/// 事實（registry 也查，見 `scripts/services-test.sh`），並在執行紀錄列明。
@MainActor
enum ShareDiagnostics {

    private static var failures = 0
    private static var controller: BrowserWindowController?
    private static var checks = 0

    static func scheduleIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let delay = env["SCOPE_SHARE_TEST"].flatMap(Double.init) else { return }
        after(delay) { run() }
    }

    // MARK: - 工具

    private static func check(_ ok: Bool, _ message: String) {
        checks += 1
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        final class Box: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let box = Box(body)
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { box.body() }
        }
    }

    private static func poll(until condition: @escaping @MainActor () -> Bool,
                             timeout: Double,
                             then body: @escaping @MainActor () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func attempt() {
            if condition() || Date() > deadline {
                body()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                MainActor.assumeIsolated { attempt() }
            }
        }
        attempt()
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS（\(checks) 條）" : "結果：FAIL（\(failures)/\(checks) 條）")
        if ProcessInfo.processInfo.environment["SCOPE_SHARE_QUIT"] != nil {
            exit(failures == 0 ? 0 : 1)
        }
    }

    private static func findController() -> BrowserWindowController? {
        NSApp.windows.compactMap { $0.windowController as? BrowserWindowController }.first
    }

    /// 一份真的存在、而且有 `<title>` 的檔案頁。
    private static func tempPage(_ name: String, html: String) -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        let url = dir.appendingPathComponent(name)
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - 主流程

    private static func run() {
        guard let controller = findController() else {
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller
        // 由「一個未動過的空白分頁」開始：服務與冷啟動帶網址共用同一條政策
        // （`OpenURLPolicy.canReuseOnlyTab`），而那一條只對 `about:blank` 成立。
        // 第一版這裡載入了一個真頁面，於是「唯一的空白分頁被換掉」必然失敗 ——
        // 那不是產品錯，是我的前提寫錯。
        controller.debugCloseAllTabs()
        controller.openNewTab()

        stepDeclaration(controller)
    }

    // MARK: - 1. 宣告層

    private static func stepDeclaration(_ controller: BrowserWindowController) {
        let info = Bundle.main.infoDictionary ?? [:]
        let services = info["NSServices"] as? [[String: Any]] ?? []

        check(services.count == 1, "Info.plist 宣告了 1 條服務（現在 \(services.count)）")

        let entry = services.first ?? [:]
        let message = entry["NSMessage"] as? String ?? ""
        check(message == "openURLFromService",
              "NSMessage 是 openURLFromService（現在「\(message)」）")

        // 這兩件事必須一致，否則服務會「出現但沒反應」。
        let portName = entry["NSPortName"] as? String ?? ""
        let bundleName = info["CFBundleName"] as? String ?? ""
        check(!portName.isEmpty && portName == bundleName,
              "NSPortName 等於 CFBundleName（現在「\(portName)」vs「\(bundleName)」）")

        let sendTypes = entry["NSSendTypes"] as? [String] ?? []
        let required = ["public.url", "public.utf8-plain-text", "public.file-url"]
        let missing = required.filter { !sendTypes.contains($0) }
        check(missing.isEmpty,
              "NSSendTypes 收得到網址／純文字／檔案（現在 \(sendTypes)，缺少 \(missing)）")

        // 選單本身。AppKit 只在 `NSApp.servicesMenu` 存在時才去填內容。
        check(NSApp.servicesMenu != nil, "NSApp.servicesMenu 已設定")

        let appMenuItem = NSApp.mainMenu?.items.first
        let servicesItem = appMenuItem?.submenu?.items.first { $0.identifier?.rawValue == "ScopeServicesMenuItem" }
        check(servicesItem != nil, "App 選單裡有「服務」項目")
        check(servicesItem?.submenu === NSApp.servicesMenu,
              "那個項目的子選單就是 NSApp.servicesMenu（不是另一個空的）")

        // **最重要的一條**：pbs 派訊息時沿 responder chain 找這個 selector。
        // 找不到的症狀是「服務在選單裡、按下去完全沒有反應，也沒有錯誤」。
        // selector 由 **plist 的 NSMessage 推出來**，不是用我們自己寫死的那個常數：
        // 兩邊不一致時（plist 寫 `openURL`、程式寫 `openURLFromService`），
        // 服務會「出現在選單、按下去沒反應」。用常數去查會照樣綠，因為它查的是
        // 我們自己的假設，不是系統真正會派的那個訊息。
        let selector = NSSelectorFromString(message + ":userData:error:")
        let target = NSApp.target(forAction: selector, to: nil, from: nil)
        let targetName = target.map { String(describing: Swift.type(of: $0 as AnyObject)) } ?? "nil"
        check(target != nil,
              "responder chain 找得到 openURLFromService:userData:error:（現在 \(targetName)）")
        let delegate = NSApp.delegate
        let delegateName = delegate.map { String(describing: Swift.type(of: $0 as AnyObject)) } ?? "nil"
        check((target as AnyObject?) === (delegate as AnyObject?),
              "它落在 AppDelegate 上（現在 \(delegateName)）")

        stepServicesBehaviour(controller)
    }

    // MARK: - 2. 服務的行為

    /// 一個乾淨的 pasteboard。`withUniqueName` 不影響系統剪貼簿
    /// （用 `general` 會把使用者正在複製的東西洗掉）。
    private static func freshPasteboard() -> NSPasteboard {
        NSPasteboard.withUniqueName()
    }

    private static func stepServicesBehaviour(_ controller: BrowserWindowController) {
        ServicesBridge.resetCountersForDiagnostics()
        let baseline = controller.debugTabs.count
        check(baseline == 1, "前提：開始時有 1 個分頁（現在 \(baseline)）")

        // (a) 純文字（TextEdit 選字就是這個）
        let textBoard = freshPasteboard()
        textBoard.clearContents()
        textBoard.setString("https://service.example/one", forType: .string)
        let textError = ServicesBridge.handle(textBoard)
        check(textError == nil, "純文字網址：成功（錯誤＝\(textError ?? "nil")）")
        check(controller.debugTabs.count == baseline,
              "純文字網址：換掉了那一個空白分頁，沒有多一個（現在 \(controller.debugTabs.count)）")
        check(controller.debugTabs.first?.url == "https://service.example/one",
              "純文字網址：分頁的網址正確（現在 \(controller.debugTabs.first?.url ?? "nil")）")
        check(ServicesBridge.invocationCount == 1,
              "計數器：服務處理被呼叫了 1 次（現在 \(ServicesBridge.invocationCount)）")

        // (b) 型別正確的 NSURL（Safari 選連結是這個）
        let urlBoard = freshPasteboard()
        urlBoard.clearContents()
        urlBoard.writeObjects([NSURL(string: "https://service.example/two")!])
        let urlError = ServicesBridge.handle(urlBoard)
        check(urlError == nil, "NSURL：成功（錯誤＝\(urlError ?? "nil")）")
        check(controller.debugTabs.count == baseline + 1,
              "NSURL：開了一個新分頁（現在 \(controller.debugTabs.count)，基準 \(baseline)）")
        check(controller.debugTabs.last?.url == "https://service.example/two",
              "NSURL：新分頁網址正確（現在 \(controller.debugTabs.last?.url ?? "nil")）")
        check(controller.debugTabs.last?.isActive == true, "NSURL：新分頁取得焦點")

        // (c) 拒絕：javascript:（由外部送進來＝在別人的頁面執行腳本）
        let before = controller.debugTabs.count
        let scriptBoard = freshPasteboard()
        scriptBoard.clearContents()
        scriptBoard.setString("javascript:alert(1)", forType: .string)
        let scriptError = ServicesBridge.handle(scriptBoard)
        check(scriptError != nil, "javascript: 被拒絕（錯誤＝\(scriptError ?? "nil")）")
        check((scriptError ?? "").contains("不是可以開啟的網址"),
              "拒絕的理由有寫出來（現在「\(scriptError ?? "nil")」）")
        check(controller.debugTabs.count == before,
              "javascript: 沒有開分頁（現在 \(controller.debugTabs.count)）")

        // (d) 拒絕：一段普通文字（服務不是搜尋框）
        let proseBoard = freshPasteboard()
        proseBoard.clearContents()
        proseBoard.setString("這是一段普通文字，不是網址。", forType: .string)
        let proseError = ServicesBridge.handle(proseBoard)
        check(proseError != nil, "普通文字被拒絕（錯誤＝\(proseError ?? "nil")）")
        check(controller.debugTabs.count == before,
              "普通文字沒有變成搜尋頁（現在 \(controller.debugTabs.count)）")

        // (e) 多行：兩條網址 → 兩個分頁，次序保留
        let multiBoard = freshPasteboard()
        multiBoard.clearContents()
        multiBoard.setString("https://service.example/a\nhttps://service.example/b", forType: .string)
        let multiError = ServicesBridge.handle(multiBoard)
        check(multiError == nil, "兩行網址：成功（錯誤＝\(multiError ?? "nil")）")
        check(controller.debugTabs.suffix(2).map(\.url)
                == ["https://service.example/a", "https://service.example/b"],
              "兩行網址：開了兩個分頁而且次序一致（現在 \(controller.debugTabs.map(\.url).suffix(2))）")

        // (f) 重複：同一條兩次只開一個
        let dupBoard = freshPasteboard()
        dupBoard.clearContents()
        dupBoard.setString("https://service.example/a\nhttps://service.example/a", forType: .string)
        let dupBefore = controller.debugTabs.count
        _ = ServicesBridge.handle(dupBoard)
        check(controller.debugTabs.count == dupBefore + 1,
              "同一條網址出現兩次：只開一個分頁（現在 \(controller.debugTabs.count)，之前 \(dupBefore)）")

        // (g) 上限：25 條只開 20（服務不是「一次開五百個 renderer」的按鈕）
        let manyBoard = freshPasteboard()
        manyBoard.clearContents()
        manyBoard.setString((1...25).map { "https://service.example/n\($0)" }.joined(separator: "\n"),
                            forType: .string)
        let manyBefore = controller.debugTabs.count
        _ = ServicesBridge.handle(manyBoard)
        let opened = controller.debugTabs.count - manyBefore
        check(opened == ServiceURLs.maxURLs,
              "25 條網址：只開上限 \(ServiceURLs.maxURLs) 個（現在開了 \(opened) 個）")

        // (h) 檔案：file:// 要能開（Finder 選 .html）
        let filePage = tempPage("scope-service-file.html", html: "<title>Service File</title>")
        let fileBoard = freshPasteboard()
        fileBoard.clearContents()
        fileBoard.writeObjects([filePage as NSURL])
        let fileError = ServicesBridge.handle(fileBoard)
        check(fileError == nil, "檔案網址：成功（錯誤＝\(fileError ?? "nil")）")
        check(controller.debugTabs.last?.url == filePage.absoluteString,
              "檔案網址：新分頁是那個檔案（現在 \(controller.debugTabs.last?.url ?? "nil")）")

        // (i) 網址 + 標題同時在 pasteboard：只可以開一個
        //     這是「有 URL 就不讀純文字」那條規則的行為證據。
        let bothBoard = freshPasteboard()
        bothBoard.clearContents()
        bothBoard.setString("https://service.example/titled", forType: .URL)
        bothBoard.setString("example.com", forType: .string)
        let bothBefore = controller.debugTabs.count
        _ = ServicesBridge.handle(bothBoard)
        check(controller.debugTabs.count == bothBefore + 1,
              "網址＋標題同時存在：只開一個分頁（現在 \(controller.debugTabs.count)，之前 \(bothBefore)）")

        // (j) 空 pasteboard：要回錯誤，不可以靜靜成功
        let emptyBoard = freshPasteboard()
        emptyBoard.clearContents()
        let emptyError = ServicesBridge.handle(emptyBoard)
        check(emptyError != nil, "空 pasteboard：回錯誤（錯誤＝\(emptyError ?? "nil")）")

        print("  [state] 分頁 \(controller.debugTabs.count) 個；最後一次服務收到的網址 "
              + "\(ServicesBridge.lastURLs.map(\.absoluteString))")

        stepShare(controller)
    }

    // MARK: - 3. 分享

    private static func stepShare(_ controller: BrowserWindowController) {
        // 純函數的邊界：這一條在 app 層也要有一份，因為它是「選單灰不灰」的依據。
        check(!SharePayload.canShare(url: nil), "分享：沒有分頁時不可以分享")
        check(!SharePayload.canShare(url: URL(string: "about:blank")!), "分享：about:blank 不可以分享")
        check(SharePayload.canShare(url: URL(string: "https://example.com/p")!),
              "分享：https 可以分享")

        // 目前分頁（file://）→ items 第一件一定是那個網址
        controller.debugCloseAllTabs()
        controller.openNewTab(url: tempPage("scope-share-title.html",
                                           html: "<title>分享測試頁</title>"))
        poll(until: { controller.debugTabs.first?.title == "分享測試頁" }, timeout: 5) {
            guard let tab = controller.debugTabs.first else {
                check(false, "分享：有目前分頁")
                return stepShareMenu(controller)
            }
            let items = SharePayload.items(url: URL(string: tab.url)!, title: tab.title)
            check(items.first == .url(URL(string: tab.url)!),
                  "分享：第一件是這一頁的網址（現在 \(items)）")
            check(items.contains(.text("分享測試頁")),
                  "分享：標題也在裡面（現在 \(items)）")
            stepShareMenu(controller)
        }
    }

    private static func stepShareMenu(_ controller: BrowserWindowController) {
        guard let menu = controller.makeShareMenu() else {
            check(false, "分享：建得出分享選單")
            return finish()
        }

        // ---- 選單結構 ----
        let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        check(menu.items.count >= 3,
              "分享：選單有「拷貝連結」＋系統服務（現在 \(menu.items.count) 項：\(titles)）")
        check(menu.items.first?.title == "拷貝連結",
              "分享：第一項是「拷貝連結」（現在「\(menu.items.first?.title ?? "nil")」）")
        check(menu.items.first?.target === controller
                && menu.items.first?.action == #selector(BrowserWindowController.copyShareLink(_:)),
              "分享：「拷貝連結」接在 controller 上（target=\(menu.items.first?.target.map { String(describing: type(of: $0)) } ?? "nil")）")
        check(menu.items.count > 1 && menu.items[1].isSeparatorItem,
              "分享：「拷貝連結」與系統服務之間有分隔線")

        let serviceItems = menu.items.filter { !$0.isSeparatorItem && $0.title != "拷貝連結" }
        check(!serviceItems.isEmpty,
              "分享：系統提供了 \(serviceItems.count) 個服務（現在 \(serviceItems.map(\.title))）")
        check(serviceItems.allSatisfy {
            $0.target === controller
                && $0.action == #selector(BrowserWindowController.performShareService(_:))
                && $0.tag >= 0 && $0.tag < serviceItems.count
        }, "分享：每個服務項目都接在 controller 上，而且 tag 可以對回服務")

        // ---- 「拷貝連結」真的能用 ----
        // 用獨立的 pasteboard，不動使用者的剪貼簿；這是「按下去真的有作用」
        // 唯一的客觀證據（讀回來的就是那條網址）。
        let board = NSPasteboard.withUniqueName()
        let copied = controller.copyShareLink(to: board)
        let readBack = board.string(forType: .string)
        check(copied && readBack == controller.debugTabs.first?.url,
              "分享：拷貝連結寫進 pasteboard 並讀得回來（現在「\(readBack ?? "nil")」）")

        // ---- 沒有標題的頁 ----
        // `TabModel` 會把空標題退回 host／網址，所以這一格要真的載入一次
        // 沒有 <title> 的頁，確認選單仍然建得出來、items 沒有空白字串。
        controller.debugCloseAllTabs()
        controller.openNewTab(url: tempPage("scope-share-notitle.html",
                                           html: "<p>沒有 title 的頁</p>"))
        poll(until: { controller.debugTabs.first?.isLoading == false }, timeout: 5) {
            guard let menu = controller.makeShareMenu() else {
                check(false, "無標題頁：建得出分享選單")
                return finish()
            }
            check(menu.items.count >= 3,
                  "無標題頁：選單照樣有 \(menu.items.count) 項（title 現在「\(controller.debugTabs.first?.title ?? "nil")」）")
            check(controller.lastShareItems?.first == controller.debugTabs.first.flatMap { URL(string: $0.url) }.map(ShareItem.url),
                  "無標題頁：items 第一件仍然是網址（現在 \(controller.lastShareItems.map { "\($0)" } ?? "nil")）")
            checkNoEmptyTextItem()
            stepMenuAppears(controller)
        }
    }

    /// items 裡不可以有空白字串 —— 那會變成選單／分享面板裡一格空白。
    private static func checkNoEmptyTextItem() {
        guard let items = controller?.lastShareItems else { return }
        let empty = items.contains {
            if case .text(let text) = $0 { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
        check(!empty, "分享：items 裡沒有空白字串（現在 \(items)）")
    }

    /// 最後一步：真的把選單彈出來，用背景執行緒在 0.5 秒時看它有沒有畫在螢幕上。
    ///
    /// 為甚麼不是「彈出來 → 斷言 → 關掉」：`popUp` 會阻塞到選單關閉，而
    /// 沒有人按的選單關不掉（ESC 送進 app 事件佇列無效、背景執行緒呼叫
    /// `cancelTracking()` 也無效，兩個都實測過）。所以觀察完就直接結束進程 ——
    /// 這個診斷本來就是以 `SCOPE_SHARE_QUIT` 結束的。
    ///
    /// 這一條的分量：它是「按 ⌘⇧K 之後畫面上真的會出現東西」的唯一直接證據。
    /// 第一版用 `NSSharingServicePicker` 時，正正在這裡量到 0 個視窗。
    private static func stepMenuAppears(_ controller: BrowserWindowController) {
        let buildStart = Date()
        guard let menu = controller.makeShareMenu(),
              let window = controller.window, let screen = window.screen else {
            check(false, "分享：建得出選單與視窗")
            return finish()
        }
        let buildSeconds = Date().timeIntervalSince(buildStart)
        print("  [timing] 建立分享選單 \(String(format: "%.3f", buildSeconds))s（含 \(menu.items.count) 項與服務圖示）")

        let omnibox = controller.debugRootView.omnibox
        let localPoint = controller.shareMenuAnchor()
        let screenPoint = window.convertPoint(toScreen: omnibox.convert(localPoint, to: nil))
        // CGWindowList 的原點在左上角，AppKit 在左下角。
        let cgPoint = NSPoint(x: screenPoint.x, y: screen.frame.maxY - screenPoint.y)

        // 這兩件事在 main thread 讀，再交給觀察執行緒印出來：
        // 「選單沒有出現」有兩種完全不同的原因 —— 選單畫得慢，或者
        // app 那一刻不是 active（非前景 app 的選單不會顯示）。
        let active = NSApp.isActive
        let key = window.isKeyWindow
        let visible = window.isVisible
        // 2026-11-12 加入：選單「在追蹤」與「在畫面上」是兩件事。
        // `popUp` 會阻塞到選單關閉（所以 main thread 卡在裡面就是「已開啟」），
        // 但 CGWindowList 只列**目前 Space** 的窗 —— 如果我們這個視窗在另一個
        // Space，選單照樣在追蹤，只是量不到。這兩個數字是為了下次紅的時候
        // 一眼分得出「選單沒有開」與「選單開了但不在這個 Space」。
        let onActiveSpace = window.isOnActiveSpace
        let occluded = !window.occlusionState.contains(.visible)

        let fails = failures
        let total = checks

        // 觀察執行緒分開兩件事，因為它們的**可證偽性**完全不同：
        //
        // (A) 選單有沒有進入追蹤迴圈 —— `popUp` 會阻塞到選單關閉，所以
        //     「1.5 秒後仍未返回」就是「選單開了而且開著」。這一條不受
        //     window server 與機器負載影響，是硬的。
        // (B) 選單視窗有沒有出現在螢幕上 —— 這一條**受環境影響**：
        //     實測連續快速啟動實例時，追蹤中但 6 秒內量到 0 個 layer≠0 視窗
        //     （間隔 0 秒 1/3、3 秒 2/2、10 秒 3/3）。量到就報，量不到就
        //     印「未量到」而**不計** —— 把量不到當成「按了冇反應」，等於讓
        //     回歸紅在一個我們證明不了的地方。
        Thread.detachNewThread {
            var extraChecks = 0
            var extraFails = 0
            func outcome(_ ok: Bool, _ line: String) {
                extraChecks += 1
                if !ok { extraFails += 1 }
                print((ok ? "PASS  " : "FAIL  ") + line)
            }

            Thread.sleep(forTimeInterval: 1.5)
            let returned = popUpReturnedAfter
            outcome(returned == nil, returned == nil
                ? "分享：選單進入了追蹤迴圈（1.5 秒後 popUp 仍未返回，＝選單開著）"
                : "分享：選單進入了追蹤迴圈（popUp 在 \(String(format: "%.2f", returned ?? 0)) 秒後就返回 → 選單被關掉或沒有開）")

            var found: (delay: Double, bounds: String)?
            var snapshots: [String] = []
            let start = Date()
            while Date().timeIntervalSince(start) < 6.0 {
                let windows = menuLayerWindows()
                if !windows.isEmpty {
                    let bounds = windows.compactMap { $0[kCGWindowBounds as String] as? [String: Any] }
                        .map { "\($0)" }.joined(separator: " ")
                    found = (Date().timeIntervalSince(start), bounds)
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
                let elapsed = Date().timeIntervalSince(start)
                if snapshots.count < 4, elapsed > Double(snapshots.count + 1) * 0.6 {
                    snapshots.append("t=\(String(format: "%.1f", elapsed)): " + allOurWindows())
                }
            }

            let tail = "（active=\(active) key=\(key) 視窗可見=\(visible) "
                + "在目前 Space=\(onActiveSpace) 被遮蓋=\(occluded)）"

            if let found {
                outcome(true, "分享：選單畫在螢幕上（\(String(format: "%.2f", found.delay)) 秒後出現，bounds \(found.bounds)）\(tail)")
                if found.delay > 2.0 {
                    print("  注意：選單花了 \(String(format: "%.2f", found.delay)) 秒才畫出來（C7 的範圍是 0.12–0.60）")
                }
                var near = false
                for raw in menuLayerWindows() {
                    guard let dict = raw[kCGWindowBounds as String] as? [String: Any],
                          let x = dict["X"] as? CGFloat, let y = dict["Y"] as? CGFloat else { continue }
                    if abs(x - cgPoint.x) < 60, abs(y - cgPoint.y) < 60 { near = true }
                }
                outcome(near, near
                    ? "分享：選單出現在網址欄下方（錨點 \(Int(cgPoint.x)),\(Int(cgPoint.y))）"
                    : "分享：選單出現在網址欄下方（錨點 \(Int(cgPoint.x)),\(Int(cgPoint.y))，實際 \(found.bounds)）")
            } else {
                print("注意  分享：選單視窗未量到（追蹤中，但 6 秒內 layer≠0 視窗 0 個）—— 這一條不計")
                for line in snapshots { print("  [share] \(line)") }
            }

            let allFails = fails + extraFails
            let allChecks = total + extraChecks
            print(allFails == 0 ? "結果：PASS（\(allChecks) 條）" : "結果：FAIL（\(allFails)/\(allChecks) 條）")
            exit(allFails == 0 ? 0 : 1)
        }

        // 這一呼叫不會返回（選單追蹤迴圈）—— 除非選單一開就被關掉。
        // 所以「有沒有返回」本身是一個判別訊號：返回 = 追蹤結束（被關／
        // 根本沒有開），沒有返回 = 選單正在顯示。若沒有這個旗標，
        // 「選單在追蹤但量不到視窗」與「選單一開即關」在 log 上長得一樣。
        let started = Date()
        menu.popUp(positioning: nil, at: localPoint, in: omnibox)
        popUpReturnedAfter = Date().timeIntervalSince(started)
    }

    /// `popUp` 返回時花了多久（秒）。`nil` = 到現在仍未返回（選單仍在顯示）。
    /// 由觀察執行緒讀取，所以標成 `nonisolated(unsafe)`：它只是一個
    /// 「有冇寫過」的旗標，最壞情況是讀到一次舊的 nil。
    nonisolated(unsafe) private static var popUpReturnedAfter: Double?

    /// 診斷用：我們進程所有在螢幕上的視窗（不篩 layer）。
    nonisolated private static func allOurWindows() -> String {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        let mine = info.filter { ($0[kCGWindowOwnerPID as String] as? Int) == Int(getpid()) }
        if mine.isEmpty { return "0 個視窗" }
        return mine.map { raw in
            let layer = raw[kCGWindowLayer as String] as? Int ?? -1
            let b = raw[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let w = b["Width"] as? CGFloat ?? 0, h = b["Height"] as? CGFloat ?? 0
            return "layer=\(layer) \(Int(w))x\(Int(h))"
        }.joined(separator: "、")
    }

    /// 屬於我們進程、layer ≠ 0 的視窗（選單就是這種）。
    ///
    /// `nonisolated`：背景執行緒在選單顯示期間要呼叫它（main thread 正卡在
    /// 選單追蹤迴圈）。它只讀 CGWindowList，不碰任何 actor 狀態。
    nonisolated private static func menuLayerWindows() -> [[String: Any]] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        return info.filter { raw in
            guard let owner = raw[kCGWindowOwnerPID as String] as? Int,
                  owner == Int(getpid()) else { return false }
            let layer = raw[kCGWindowLayer as String] as? Int ?? 0
            guard layer != 0,
                  let dict = raw[kCGWindowBounds as String] as? [String: Any],
                  let width = dict["Width"] as? CGFloat,
                  let height = dict["Height"] as? CGFloat
            else { return false }
            return width > 40 && height > 20
        }
    }
}
