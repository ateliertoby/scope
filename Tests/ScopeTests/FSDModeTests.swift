import AppKit
import Foundation
import Testing

@testable import Browser
@testable import Shell

/// FSD 模式：誤觸不到頁面、不打斷 Agent；要連按兩下才接管。
@Suite("FSD 駕駛模式")
@MainActor
struct FSDModeTests {

    private final class Clock { var now: TimeInterval = 100 }

    // MARK: - 模型

    @Test("isAgentControlled；rawValue")
    func controlModel() {
        #expect(!TabControl.manual.isAgentControlled)
        #expect(TabControl.autopilot.isAgentControlled)
        #expect(TabControl.fsd.isAgentControlled)
        #expect(TabControl.fsd.rawValue == "fsd")
    }

    @Test("只有 Agent 開的分頁可以進入 fsd")
    func fsdRequiresAgentOrigin() {
        let store = makeStore()
        let url = URL(string: "https://a.example")!
        let user = store.newTab(url: url)
        var changes = 0
        store.onChange = { changes += 1 }
        #expect(store.setControl(.fsd, for: user.id) === user)
        #expect(user.control == .manual && changes == 0)
        store.setControl(.autopilot, for: user.id)
        store.setControl(.fsd, for: user.id)
        #expect(user.control == .autopilot)

        #expect(store.newTab(url: url, control: .fsd).control == .manual)

        let agent = store.newTab(url: url, origin: .agent, control: .fsd)
        #expect(agent.control == .fsd)
        store.setControl(.manual, for: agent.id)
        store.setControl(.fsd, for: agent.id)
        #expect(agent.control == .fsd)
    }

    // MARK: - 判斷

    private func decide(_ type: NSEvent.EventType, key: UInt16 = 0, mods: NSEvent.ModifierFlags = [],
                        isRepeat: Bool = false, click: Bool = false, focus: Bool = false,
                        armed: Bool = false) -> AutopilotTakeover.Decision {
        AutopilotTakeover.decide(type: type, keyCode: key, modifiers: mods, isRepeat: isRepeat, control: .fsd,
                                 clickInContent: click, focusInContent: focus, fsdTakeoverArmed: armed)
    }

    @Test("內容區的點擊／捲動／打字：吃掉，不接管（armed 也一樣）", arguments: [false, true])
    func swallowsAccidents(armed: Bool) {
        for type: NSEvent.EventType in [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel] {
            #expect(decide(type, click: true, armed: armed) == .swallow)
            #expect(decide(type, click: false, armed: armed) == .ignore)   // 工具列、分頁列
        }
        #expect(decide(.keyDown, key: 0, focus: true, armed: armed) == .swallow)
        #expect(decide(.keyDown, key: 0, mods: [.shift], focus: true, armed: armed) == .swallow)
        #expect(decide(.keyDown, key: 53, mods: [.shift], focus: true, armed: armed) == .swallow)
        #expect(decide(.keyDown, key: 0, focus: false, armed: armed) == .ignore)                  // 網址欄
        #expect(decide(.keyDown, key: 17, mods: [.command], focus: true, armed: armed) == .ignore) // ⌘T
        #expect(decide(.leftMouseUp, click: true, armed: armed) == .ignore)
    }

    @Test("Esc：第一下 arm，第二下接管；長按的重複不算")
    func doubleEscape() {
        for focus in [false, true] {
            #expect(decide(.keyDown, key: 53, focus: focus) == .armTakeover)
            #expect(decide(.keyDown, key: 53, focus: focus, armed: true) == .takeover(consume: true))
            #expect(decide(.keyDown, key: 53, isRepeat: true, focus: focus, armed: true) == .swallow)
        }
        #expect(decide(.keyDown, key: 53, mods: [.command], armed: true) == .ignore)
    }

    @Test("armed 對 autopilot／manual 沒有影響")
    func armedOnlyMattersInFSD() {
        func escape(_ control: TabControl) -> AutopilotTakeover.Decision {
            AutopilotTakeover.decide(type: .keyDown, keyCode: 53, modifiers: [], control: control,
                                     clickInContent: false, focusInContent: true, fsdTakeoverArmed: true)
        }
        #expect(escape(.manual) == .ignore)
        #expect(escape(.autopilot) == .takeover(consume: true))
    }

    // MARK: - Gate

    @Test("gate：時限之內有效、過了失效、逐分頁、可取消",
          arguments: [(FSDTakeoverGate.Source.escape, 1.0), (.toolbar, 1.5)])
    func gateTiming(source: FSDTakeoverGate.Source, timeout: TimeInterval) {
        let clock = Clock()
        var gate = FSDTakeoverGate(now: { clock.now })
        let tab = UUID()
        #expect(!gate.isArmed(for: tab))

        gate.arm(source, for: tab)
        #expect(gate.isArmed(for: tab))
        #expect(!gate.isArmed(for: UUID()))
        clock.now += timeout
        #expect(gate.isArmed(for: tab))
        clock.now += 0.001
        #expect(!gate.isArmed(for: tab))

        // 過期之後重新計時。
        gate.arm(source, for: tab)
        #expect(gate.isArmed(for: tab))
        gate.disarm()
        #expect(!gate.isArmed(for: tab))

        // 換一個分頁 arm：舊的作廢。
        let other = UUID()
        gate.arm(source, for: tab)
        gate.arm(source, for: other)
        #expect(!gate.isArmed(for: tab) && gate.isArmed(for: other))
    }

    // MARK: - 工具列與分頁列

    @Test("工具列：藍／紫／橙與提示")
    func toolbarStates() {
        let toolbar = NavigationToolbarView(omnibox: OmniboxView())
        func state(_ control: TabControl, armed: Bool = false) -> (isActive: Bool, toolTip: String?, tint: NSColor?) {
            toolbar.update(canGoBack: false, canGoForward: false, isLoading: false, isPinModeActive: false,
                           isObservationVisible: false, control: control, fsdTakeoverArmed: armed)
            return toolbar.debugAutopilotButtonState
        }
        let fsd = state(.fsd)
        #expect(fsd.isActive && fsd.tint == .systemPurple)
        #expect(fsd.toolTip == "FSD 全自動中 — 連按兩下此掣或連按兩下 Esc 接管")
        let armed = state(.fsd, armed: true)
        #expect(armed.isActive && armed.tint == .systemOrange)
        #expect(armed.toolTip == "再按一次即可接管控制權（Takeover）")
        #expect(state(.fsd).tint == .systemPurple)
        #expect(state(.autopilot).tint == .controlAccentColor)
        let manual = state(.manual)
        #expect(!manual.isActive && manual.toolTip == "交給 Agent 駕駛（Handover）")
    }

    @Test("分頁列：FSD 紫色、Co-Pilot 強調色、manual 沒有")
    func tabStripIndicators() {
        let store = makeStore()
        let tab = store.newTab(url: URL(string: "https://a.example")!, origin: .agent, control: .fsd)
        let strip = TabStripView()
        func indicator() -> (dot: CGColor?, border: CGColor?, borderWidth: CGFloat, toolTip: String?) {
            strip.reload(tabs: store.tabs, activeID: tab.id)
            return strip.debugIndicator(for: tab.id)
        }
        func resolved(_ color: NSColor) -> CGColor? {
            var result: CGColor?
            strip.effectiveAppearance.performAsCurrentDrawingAppearance { result = color.cgColor }
            return result
        }
        let fsd = indicator()
        #expect(fsd.dot == resolved(.systemPurple))
        #expect(fsd.border == resolved(NSColor.systemPurple.withAlphaComponent(0.65)) && fsd.borderWidth == 1)
        #expect(fsd.toolTip == tab.title + " — FSD 全自動中（連按兩下 Esc 接管）")

        store.setControl(.autopilot, for: tab.id)
        #expect(indicator().dot == resolved(.controlAccentColor))
        #expect(indicator().toolTip == tab.title + " — Agent 駕駛中（點擊內容或按 Esc 接管）")

        store.setControl(.manual, for: tab.id)
        #expect(indicator().dot == nil && indicator().borderWidth == 0)
        #expect(indicator().toolTip == tab.title)
    }

    // MARK: - 視窗

    private struct Window {
        let controller: BrowserWindowController
        let root: BrowserRootView
        let store: TabStore
        let tab: TabModel
        let clock: Clock

        @MainActor var tint: NSColor? { root.toolbar.debugAutopilotButtonState.tint }
        @MainActor func click() { root.toolbar.debugClickAutopilotButton() }
        @MainActor func key(_ code: UInt16, isRepeat: Bool = false) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "a", charactersIgnoringModifiers: "a", isARepeat: isRepeat, keyCode: code))
            return controller.handleUserInputTakeover(for: event)
        }
    }

    private func makeWindow() throws -> Window {
        let controller = BrowserWindowController(mode: .secondary)
        let clock = Clock()
        controller.fsdTakeoverGate = FSDTakeoverGate(now: { clock.now })
        let root = try #require(controller.window?.contentView as? BrowserRootView)
        let store = controller.agentContext.store
        let tab = store.newTab(url: URL(string: "about:blank")!, origin: .agent, control: .fsd)
        #expect(store.activeID == tab.id)
        return Window(controller: controller, root: root, store: store, tab: tab, clock: clock)
    }

    @Test("按鈕：第一下變橙，時限內第二下接管；之後在 manual／autopilot 之間切換")
    func buttonTakeover() throws {
        let w = try makeWindow()
        #expect(w.tint == .systemPurple)
        w.click()
        #expect(w.tab.control == .fsd && w.tint == .systemOrange)
        w.clock.now += 1.4
        w.click()
        #expect(w.tab.control == .manual)
        #expect(!w.controller.fsdTakeoverGate.isArmed(for: w.tab.id))
        w.click()
        #expect(w.tab.control == .autopilot && w.tint == .controlAccentColor)
        w.click()
        #expect(w.tab.control == .manual)
    }

    @Test("按鈕：過了 1.5 秒第二下只是重新 arm")
    func buttonExpiry() throws {
        let w = try makeWindow()
        w.click()
        w.clock.now += 1.6
        w.click()
        #expect(w.tab.control == .fsd && w.tint == .systemOrange)
        w.click()
        #expect(w.tab.control == .manual)
    }

    @Test("Esc：兩下都吃掉；長按重複不接管；過了 1 秒重來；最後接管")
    func escapeTakeover() throws {
        let w = try makeWindow()
        #expect(try w.key(53))
        #expect(w.tab.control == .fsd && w.tint == .systemOrange)
        #expect(try w.key(53, isRepeat: true))
        #expect(w.tab.control == .fsd)
        w.clock.now += 1.1
        #expect(try w.key(53))
        #expect(w.tab.control == .fsd)
        w.clock.now += 0.5
        #expect(try w.key(53))
        #expect(w.tab.control == .manual)
        // 已經是 manual：Esc 照常傳給頁面。
        #expect(try !w.key(53))
    }

    @Test("按了 Esc 之後按鈕寫著「再按一次」：那一下點擊有效")
    func escapeThenButton() throws {
        let w = try makeWindow()
        _ = try w.key(53)
        w.click()
        #expect(w.tab.control == .manual)
    }

    @Test("焦點在頁面時打字：FSD 吃掉、不接管；Co-Pilot 接管並放行")
    func typingInContent() throws {
        final class Focusable: NSView { override var acceptsFirstResponder: Bool { true } }
        let w = try makeWindow()
        let page = Focusable(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        w.root.contentContainer.addSubview(page)
        #expect(w.controller.window?.makeFirstResponder(page) == true)
        #expect(try w.key(0))
        #expect(w.tab.control == .fsd)

        w.store.setControl(.autopilot, for: w.tab.id)
        #expect(w.controller.window?.makeFirstResponder(page) == true)
        #expect(try !w.key(0))
        #expect(w.tab.control == .manual)
    }

    @Test("切走分頁再切回來、或被 release：第一下作廢")
    func disarmsOnChange() throws {
        let w = try makeWindow()
        w.click()
        w.store.newTab(url: URL(string: "about:blank")!)
        #expect(!w.controller.fsdTakeoverGate.isArmed(for: w.tab.id))
        w.store.activate(w.tab.id)
        #expect(w.tint == .systemPurple)
        w.click()
        #expect(w.tab.control == .fsd)

        _ = w.controller.agentContext.releaseTab(id: w.tab.id)
        #expect(!w.controller.fsdTakeoverGate.isArmed(for: w.tab.id))
        w.store.setControl(.fsd, for: w.tab.id)
        #expect(w.tint == .systemPurple)
    }

    @Test("時限到了自動由橙變回紫（真的計時器）", arguments: [FSDTakeoverGate.Source.escape, .toolbar])
    func autoDisarm(source: FSDTakeoverGate.Source) async throws {
        let w = try makeWindow()
        // 假時鐘不動：變回紫色只可能是排程的 disarm。
        if source == .escape { _ = try w.key(53) } else { w.click() }
        #expect(w.tint == .systemOrange)
        for _ in 0..<100 where w.tint != .systemPurple {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(w.tint == .systemPurple && w.tab.control == .fsd)
        w.click()
        #expect(w.tab.control == .fsd)
    }

    // MARK: - Bridge

    private final class Box { var response: BridgeHTTPResponse? }

    private struct Harness {
        let store: TabStore
        let server: AgentBridgeServer
        let docks: () -> Int
    }

    private func makeStore() -> TabStore {
        TabStore(makeSurface: { FakeSurface(frame: .zero) },
                 downloadsDirectory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("scope-fsd-\(UUID().uuidString)"))
    }

    private func makeHarness() -> Harness {
        final class Counter { var value = 0 }
        let store = makeStore()
        let provider = AgentContextProvider(store: store, scrolls: ScrollRegistry(), observation: { nil },
                                            window: { nil }, content: { nil })
        provider.actErrorSettleDelay = 0  // M7：act 同步完成（newErrors 的 settle 另有測試）
        let config = BridgeConfig(enabled: false, port: 0, tokenPath: URL(fileURLWithPath: "/dev/null"),
                                  disabledReason: "test")
        let server = AgentBridgeServer(config: config) { provider }
        let counter = Counter()
        server.dockWindow = { _ in
            counter.value += 1
            return (provider, DockPlacement(frame: .zero, side: .right, overlapped: false))
        }
        return Harness(store: store, server: server, docks: { counter.value })
    }

    private func call(_ h: Harness, _ method: String, _ path: String,
                      _ body: String = "") -> (status: Int, json: [String: Any]) {
        let box = Box()
        h.server.route(BridgeRequest(method: method, path: path, body: Data(body.utf8))) { box.response = $0 }
        guard let response = box.response else {
            Issue.record("\(method) \(path) 沒有同步回應")
            return (-1, [:])
        }
        let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        return (response.status, json ?? [:])
    }

    private func openFSD(_ h: Harness) throws -> TabModel {
        let response = call(h, "POST", "/tabs", #"{"url":"https://a.example/","control":"fsd"}"#)
        #expect(response.status == 201)
        #expect(response.json["control"] as? String == "fsd")
        let id = try #require(UUID(uuidString: response.json["id"] as? String ?? ""))
        return try #require(h.store.tab(id: id))
    }

    @Test("POST /tabs、/window/dock：control 可選 autopilot／fsd，預設 autopilot")
    func createControl() throws {
        let h = makeHarness()
        let tab = try openFSD(h)
        #expect(tab.control == .fsd && tab.origin == .agent)
        #expect(call(h, "POST", "/tabs", #"{"control":"autopilot"}"#).json["control"] as? String == "autopilot")
        #expect(call(h, "POST", "/tabs").json["control"] as? String == "autopilot")

        for (body, expected) in [(#"{"url":"http://localhost/","control":"fsd"}"#, TabControl.fsd),
                                 (#"{"url":"http://localhost/"}"#, .autopilot)] {
            let docked = call(h, "POST", "/window/dock", body)
            #expect(docked.status == 200)
            let id = try #require(UUID(uuidString: docked.json["tab_id"] as? String ?? ""))
            #expect(h.store.tab(id: id)?.control == expected)
            #expect(h.store.tab(id: id)?.origin == .agent)
        }
    }

    @Test("control 不合法 → 400，不開分頁、不動視窗",
          arguments: [#""manual""#, #""invalid""#, #""FSD""#, #""""#, "null", "1", "true", "[]"])
    func invalidControl(value: String) {
        let h = makeHarness()
        let body = #"{"url":"http://localhost/","control":\#(value)}"#
        #expect(call(h, "POST", "/tabs", body).status == 400)
        #expect(call(h, "POST", "/window/dock", body).status == 400)
        #expect(h.store.count == 0 && h.docks() == 0)
    }

    @Test("act、viewport、release、DELETE 在 FSD 分頁都可以；接管之後 409")
    func writesOnFSD() throws {
        let h = makeHarness()
        let tab = try openFSD(h)
        let path = "/tabs/\(tab.id.uuidString)"
        #expect(call(h, "POST", path + "/act", #"{"action":"reload"}"#).status == 200)
        #expect(call(h, "POST", path + "/viewport", #"{"viewport":"mobile"}"#).status == 200)
        #expect(call(h, "POST", path + "/release").json["control"] as? String == "manual")
        #expect(call(h, "POST", path + "/act", #"{"action":"reload"}"#).status == 409)
        #expect(call(h, "POST", path + "/viewport", #"{"viewport":"mobile"}"#).status == 409)
        #expect(call(h, "DELETE", path).status == 409)

        let other = try openFSD(h)
        #expect(call(h, "DELETE", "/tabs/\(other.id.uuidString)").status == 200)
        #expect(h.store.tab(id: other.id) == nil)
    }

    @Test("FSD 的非同步動作：等待期間仍在駕駛 → 200，被接管 → 409")
    func asyncActRechecks() async throws {
        let h = makeHarness()
        for takeover in [false, true] {
            let tab = try openFSD(h)
            let box = Box()
            h.server.route(BridgeRequest(method: "POST", path: "/tabs/\(tab.id.uuidString)/act",
                                         body: Data(#"{"action":"wait","ms":50}"#.utf8))) { box.response = $0 }
            if takeover { h.store.setControl(.manual, for: tab.id) }
            for _ in 0..<100 where box.response == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(box.response?.status == (takeover ? 409 : 200))
        }
    }

    @Test("配額：FSD 與 Co-Pilot 一起數，滿 8 個回 429")
    func quota() throws {
        let h = makeHarness()
        for index in 0..<AgentContextProvider.maxAutopilotTabs {
            let control = index.isMultiple(of: 2) ? "fsd" : "autopilot"
            #expect(call(h, "POST", "/tabs", #"{"control":"\#(control)"}"#).status == 201)
        }
        for control in ["fsd", "autopilot"] {
            let body = #"{"url":"http://localhost/","control":"\#(control)"}"#
            #expect(call(h, "POST", "/tabs", body).status == 429)
            #expect(call(h, "POST", "/window/dock", body).status == 429)
        }
        #expect(h.docks() == 0)
    }
}
