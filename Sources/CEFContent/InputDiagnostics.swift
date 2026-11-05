import AppKit
import Foundation

/// C2 的客觀驗證：焦點、點擊、鍵盤、滾輪。
///
/// 為什麼要這一套：C2 的四件事全部是「手感」，但其中三件可以用程式斷言 ——
/// 只要我們能把 DOM 狀態讀回來。
///
/// | 問題 | 以前的答案 | 現在 |
/// |---|---|---|
/// | 打字有沒有進到頁面？ | 只能問人 | `textarea.value` |
/// | 點擊有沒有命中元素？ | 只能問人 | `document.activeElement.id` |
/// | 滾輪有沒有捲動？ | 只能問人 | `window.scrollY` |
/// | 焦點在誰身上？ | 只能猜 | `firstResponder` 與 CEF view 的物件比對 |
///
/// 唯一仍然只能靠人的是**中文輸入法**：候選字窗的位置、組字中的 Enter
/// 與方向鍵，沒有辦法用合成事件驗（合成事件沒有 IME 的 marked text）。
///
/// 用法：
/// ```
/// SCOPE_TEST_PAGE=1 SCOPE_INPUT_TEST=6 ./build/Scope.app/Contents/MacOS/Scope
/// ```
@MainActor
public enum InputDiagnostics {

    private static var failures: [String] = []

    public static func scheduleIfRequested() {
        let environment = ProcessInfo.processInfo.environment

        // `SCOPE_TEST_PAGE=1` 單獨用也可以：載入測試頁讓人工驗輸入法。
        // 一定要等到 app 啟動之後才碰 surface —— `scheduleIfRequested()` 是在
        // `boot()` 裡呼叫的，那時 `applicationDidFinishLaunching` 還沒跑，
        // `CEFSurfaceRegistry` 是空的（第一版就是這樣靜靜地量錯頁面）。
        // `--selftest-page` 是給 `open -n Scope.app --args --selftest-page` 用的：
        // `open` 沒有可靠的辦法傳環境變數（`--env` 不生效、`launchctl setenv`
        // 需要特權），但命令列參數一定傳得到。
        let wantsTestPage = environment["SCOPE_TEST_PAGE"] != nil
            || CommandLine.arguments.contains("--selftest-page")
        if wantsTestPage {
            loadTestPageWhenReady(attempt: 0)
        }

        guard let startDelay = environment["SCOPE_INPUT_TEST"].flatMap(Double.init) else {
            return
        }

        Timer.scheduledTimer(withTimeInterval: startDelay, repeats: false) { _ in
            MainActor.assumeIsolated {
                if wantsTestPage {
                    loadTestPage()
                }
                // 載入是非同步的：給 renderer 時間把 DOM 建好再量。
                delay(2.5) {
                    run()
                }
            }
        }
    }

    /// 等 registry 出現第一個 surface 才載入頁面。
    private static func loadTestPageWhenReady(attempt: Int) {
        guard attempt < 50 else {
            print("[input] 等不到 surface，測試頁沒有載入")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                if CEFSurfaceRegistry.live.isEmpty {
                    loadTestPageWhenReady(attempt: attempt + 1)
                } else {
                    loadTestPage()
                }
            }
        }
    }

    // MARK: - 測試頁

    private static func loadTestPage() {
        guard let url = Bundle.main.url(forResource: "selftest", withExtension: "html") else {
            print("[input] 找不到 selftest.html（要先 ./scripts/build-app.sh 複製資源）")
            return
        }
        guard let surface = CEFSurfaceRegistry.live.first else {
            print("[input] 還沒有任何 surface，測試頁載入失敗")
            return
        }
        print("[input] 載入測試頁 \(url.lastPathComponent)")
        surface.load(url)
    }

    // MARK: - 主流程

    private static func run() {
        guard let window = NSApp.windows.first(where: { $0.isVisible }),
              let surface = CEFSurfaceRegistry.live.first(where: { $0.isBrowserCreated })
        else {
            print("[input] 找不到可見視窗或已建立的 browser")
            exit(2)
        }
        // 視窗不是 key 的話，下面的點擊與鍵盤全部會被系統當成
        // 「把視窗帶到前面」—— 一整批斷言紅，而產品其實是對的。
        WindowActivation.ensureKey(window) {
            runMeasurements(window: window, surface: surface)
        }
    }

    private static func runMeasurements(window: NSWindow, surface: CEFSurface) {
        print("")
        print("== 焦點 ==")
        let responder = window.firstResponder
        print("  window.isKeyWindow = \(window.isKeyWindow)")
        print("  firstResponder     = \(responder.map { String(describing: type(of: $0)) } ?? "nil")")
        print("  CEF 的 view        = \(surface.debugContentResponderClass)")

        let contentView = surface.debugContentResponderView
        if let responder, let contentView {
            // 不可以直接 === 比對：`GetWindowHandle()` 回的是 CEF 的外層容器
            // （`CefBrowserHostView`），真正的 first responder 是它裡面的
            // `RenderWidgetHostViewCocoa`（那個才是 NSTextInputClient）。
            // 所以要問「responder 是不是在 CEF 的子樹裡」。
            let inside = isDescendant(responder as? NSView, of: contentView)
            record("焦點在 CEF 的內容 view 上（不是外殼）", inside)
        } else {
            record("焦點在 CEF 的內容 view 上（不是外殼）", false)
        }

        // 輸入法的前提：AppKit 只會把 marked text（組字）送給 conform
        // `NSTextInputClient` 的 responder。這一條成立的話，系統 IME 的
        // 組字、候選字定位就由 Chromium 自己處理；不成立就永遠打不到中文。
        // 仍然要人眼的是「候選字窗的位置對不對」，不是「能不能組字」。
        record("first responder 支援 NSTextInputClient（IME 前提）",
               (responder as? NSTextInputClient) != nil)

        // 先確認頁面真的載好了，再開始點。`document.readyState` 是最直接的證據。
        probe(surface, "document.readyState") { state in
            print("  document.readyState = \(state)")
            record("測試頁已載入", state == "complete")
            measureTextArea(surface, window: window)
        }
    }

    /// 取得 textarea 在頁面上的位置，再用真實的 AppKit 事件點它。
    ///
    /// 不用寫死的座標：視窗大小、字體、padding 都會影響位置，寫死等於
    /// 每次改 CSS 就要改測試。
    private static func measureTextArea(_ surface: CEFSurface, window: NSWindow) {
        let expression = "JSON.stringify(document.getElementById('ta').getBoundingClientRect())"
        probe(surface, expression) { json in
            guard let rect = Rect(json: json) else {
                print("[input] 拿不到 textarea 的位置：\(json)")
                finish()
                return
            }
            print("")
            print("== 點擊 ==")
            print("  textarea rect（CSS px）= x:\(rect.x) y:\(rect.y) w:\(rect.width) h:\(rect.height)")

            let point = windowPoint(for: rect.center, in: surface.view)
            print("  window 座標 = (\(Int(point.x)), \(Int(point.y)))")

            sendMouse(.leftMouseDown, at: point, in: window)
            sendMouse(.leftMouseUp, at: point, in: window)

            delay(0.5) {
                probe(surface, "String(document.activeElement && document.activeElement.id)") { id in
                    print("  點擊後 activeElement.id = \(id)")
                    record("點擊命中 textarea", id == "ta")
                    typeIntoPage(surface, window: window, rect: rect)
                }
            }
        }
    }

    private static func typeIntoPage(_ surface: CEFSurface, window: NSWindow, rect: Rect) {
        print("")
        print("== 鍵盤 ==")
        // 走真正的 AppKit 路徑：window.sendEvent → first responder。
        // 這正是「打字打不進去」出事的那一段，所以不能改用
        // CefBrowserHost::SendKeyEvent 繞過去。
        for (character, keyCode) in [("a", UInt16(0)), ("b", UInt16(11))] {
            sendKey(character, keyCode: keyCode, in: window)
        }

        delay(0.4) {
            probe(surface, "String(document.getElementById('ta').value)") { value in
                print("  textarea.value = \"\(value)\"")
                record("鍵盤輸入進到頁面", value == "ab")
                scrollPage(surface, rect: rect)
            }
        }
    }

    private static func scrollPage(_ surface: CEFSurface, rect: Rect) {
        print("")
        print("== 滾輪 ==")
        // 對照組：先證明這一頁「本身可以捲」。
        //
        // 沒有這一步，`scrollY == 0` 有兩個完全不同的解釋：滾輪事件沒送到，
        // 或者頁面根本沒有可捲的內容。少了對照，就會在錯的方向上找原因。
        probe(surface, "String(window.scrollY)") { before in
            probe(surface, "(function(){window.scrollTo(0,400);return String(window.scrollY);})()") { after in
                print("  scrollY：\(before) → JS scrollTo(0,400) → \(after)")
                record("頁面本身可以捲動（對照組）", (Double(after) ?? 0) >= 399)
                surface.debugProbe("String(window.scrollTo(0,0))") { _ in
                    // CEF 的 `SendMouseWheelEvent` 沒有寫明 delta 的單位
                    // （標頭只寫 "movement delta"）。macOS 走 precise scrolling，
                    // 單位是像素而不是「格」，但換算隨版本變，所以逐一試 ——
                    // 這是唯一能把「我傳錯單位」與「滾輪真的壞了」分開的方法。
                    tryScroll(surface, rect: rect, candidates: [-10, -60, -240], index: 0)
                }
            }
        }
    }

    private static func tryScroll(_ surface: CEFSurface, rect: Rect,
                                  candidates: [Int32], index: Int) {
        guard index < candidates.count else {
            record("滾輪令頁面捲動", false)
            finish()
            return
        }
        let delta = candidates[index]

        // 走 AppKit 路徑，不是 `CefBrowserHost::SendMouseWheelEvent`。
        //
        // 實測：後者在 **windowed** 模式下會送出無效的 Mojo 訊息
        // （`VALIDATION_ERROR_UNKNOWN_ENUM_VALUE` / `blink.mojom.WidgetInputHandler`
        // 拒絕 message 10），四個不同的 delta 全部 scrollY=0。
        // 那個 API 是為 OSR 設計的；windowed 的輸入本來就應該來自原生 view。
        //
        // 所以這裡建立一個真正的 scrollWheel NSEvent，交給 CEF 那個 view ——
        // 也就是滑鼠停在內容區時 AppKit 會交去的同一個對象。
        // 唯一沒有經過的是 hit test，而 hit test 已經由上面的點擊測試證明。
        let delivered = sendScrollWheel(delta: delta, to: surface, window: NSApp.keyWindow)

        delay(0.4) {
            probe(surface, "String(window.scrollY)") { raw in
                let scrollY = Double(raw.trimmingCharacters(in: .whitespaces)) ?? 0
                print("  deltaY=\(delta)（AppKit 事件，送出=\(delivered ? "Y" : "N")）→ scrollY=\(raw)")
                if scrollY > 0 {
                    record("滾輪令頁面捲動", true)
                    finish()
                } else {
                    tryScroll(surface, rect: rect, candidates: candidates, index: index + 1)
                }
            }
        }
    }

    /// 建立一個真正的 scrollWheel 事件並交給 CEF 的 view。
    ///
    /// `NSEvent` 沒有公開的 scrollWheel 建構子，所以繞道 `CGEvent`：
    /// 建立 CGEvent 不需要任何權限（**送出到系統**才需要 Accessibility），
    /// 而我們只是把它轉成 NSEvent 交給自己視窗裡的一個 view。
    private static func sendScrollWheel(delta: Int32, to surface: CEFSurface,
                                        window: NSWindow?) -> Bool {
        guard let cg = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        ), let event = NSEvent(cgEvent: cg) else {
            return false
        }

        // first responder 就是 `RenderWidgetHostViewCocoa`（前面已驗），
        // 它才是處理 scrollWheel 的那一層。
        guard let target = (window?.firstResponder as? NSView)
            ?? surface.debugContentResponderView else {
            return false
        }
        target.scrollWheel(with: event)
        return true
    }

    // MARK: - 判定

    private static func record(_ label: String, _ passed: Bool) {
        print("  \(passed ? "PASS" : "FAIL")  \(label)")
        if !passed {
            failures.append(label)
        }
    }

    private static func finish() {
        print("")
        if failures.isEmpty {
            print("結果：PASS（焦點、點擊、鍵盤、滾輪全部成立）")
            exit(0)
        }
        print("結果：FAIL —— \(failures.joined(separator: "、"))")
        print("注意：中文輸入法（候選字窗、組字中的 Enter／方向鍵）無法用合成事件驗，仍然要人眼確認。")
        exit(2)
    }

    // MARK: - 工具

    private static func probe(_ surface: CEFSurface, _ expression: String,
                              completion: @escaping @MainActor (String) -> Void) {
        surface.debugProbe(expression) { result in
            completion(result)
        }
    }

    private static func delay(_ seconds: Double, _ block: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated(block)
        }
    }

    /// responder 是不是 `ancestor` 本身或它的子孫。
    private static func isDescendant(_ view: NSView?, of ancestor: NSView) -> Bool {
        var current = view
        while let node = current {
            if node === ancestor {
                return true
            }
            current = node.superview
        }
        return false
    }

    /// CSS px（原點在左上）→ window 座標（原點在左下）。
    private static func windowPoint(for cssPoint: CGPoint, in contentView: NSView) -> NSPoint {
        let rect = contentView.convert(contentView.bounds, to: nil)
        return NSPoint(
            x: rect.minX + cssPoint.x,
            y: rect.maxY - cssPoint.y
        )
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
            print("  [input] 建立 \(type) 事件失敗")
            return
        }
        window.sendEvent(event)
    }

    private static func sendKey(_ character: String, keyCode: UInt16, in window: NSWindow) {
        guard let down = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            print("  [input] 建立 keyDown 事件失敗")
            return
        }
        window.sendEvent(down)

        if let up = NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: keyCode
        ) {
            window.sendEvent(up)
        }
    }
}

/// `getBoundingClientRect()` 的最小投影。
private struct Rect {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init?(json: String) {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = object["x"] as? Double,
              let y = object["y"] as? Double,
              let width = object["width"] as? Double,
              let height = object["height"] as? Double
        else {
            return nil
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    var center: CGPoint {
        CGPoint(x: x + width / 2, y: y + height / 2)
    }
}
