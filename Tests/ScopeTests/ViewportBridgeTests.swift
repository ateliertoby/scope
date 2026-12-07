import AppKit
import Foundation
import Testing

@testable import Browser
@testable import Shell

/// M6 M2：視口與停靠的 bridge 端點。經 `AgentBridgeServer.route` 驗 Agent 真正收到的
/// 回應；`dockWindow` 換成假的，測試不會搬真的視窗。
@Suite("M6 M2 Viewport / Dock Bridge")
@MainActor
struct ViewportBridgeTests {

    private final class Log {
        var docks: [BridgeWindowDockRequest] = []
        var viewports: [(profile: ViewportProfile, tab: UUID, resize: Bool)] = []
        var response: BridgeHTTPResponse?
        var autopilotCount = 0
    }

    private struct Harness {
        let store: TabStore
        /// 被停靠的那個視窗（與 `store` 是兩個不同的視窗）。
        let dockedStore: TabStore
        let server: AgentBridgeServer
        let log: Log
    }

    private static let placement = DockPlacement(frame: CGRect(x: 808, y: 100, width: 393, height: 600),
                                                 side: .right, overlapped: false)

    private func makeHarness(viewportHook: Bool = false) -> Harness {
        let log = Log()
        var hook: (@MainActor (ViewportProfile, TabModel, Bool) -> Void)?
        if viewportHook {
            hook = { profile, tab, resize in
                log.viewports.append((profile: profile, tab: tab.id, resize: resize))
            }
        }
        func make() -> (TabStore, AgentContextProvider) {
            let store = TabStore(makeSurface: { FakeSurface(frame: .zero) },
                                 downloadsDirectory: FileManager.default.temporaryDirectory
                                    .appendingPathComponent("scope-viewport-\(UUID().uuidString)"))
            let provider = AgentContextProvider(
                store: store, scrolls: ScrollRegistry(), observation: { nil },
                window: { nil }, content: { nil },
                applyViewport: hook,
                autopilotTabCount: { log.autopilotCount })
            return (store, provider)
        }
        let (store, provider) = make()
        let (dockedStore, dockedProvider) = make()
        let config = BridgeConfig(enabled: false, port: 0, tokenPath: URL(fileURLWithPath: "/dev/null"),
                                  disabledReason: "test")
        let server = AgentBridgeServer(config: config) { provider }
        server.tabProvider = { dockedStore.tab(id: $0) == nil ? nil : dockedProvider }
        server.dockWindow = { request in
            log.docks.append(request)
            return (dockedProvider, Self.placement)
        }
        return Harness(store: store, dockedStore: dockedStore, server: server, log: log)
    }

    private func call(_ h: Harness, _ method: String, _ path: String, _ body: String = "") -> BridgeHTTPResponse {
        h.log.response = nil
        h.server.route(BridgeRequest(method: method, path: path, body: Data(body.utf8))) {
            h.log.response = $0
        }
        guard let response = h.log.response else {
            Issue.record("\(method) \(path) 沒有同步回應")
            return .error(status: -1, message: "no response")
        }
        return response
    }

    private func json(_ response: BridgeHTTPResponse) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    private func agentTab(_ store: TabStore) -> TabModel {
        store.newTab(url: URL(string: "https://a.example")!, origin: .agent, control: .autopilot)
    }

    // MARK: - 路由

    @Test("路由與方法白名單；health 是 m6-m2")
    func routes() {
        let id = UUID()
        #expect(BridgeRoute(method: "POST", path: "/tabs/\(id)/viewport") == .viewportTab(id))
        #expect(BridgeRoute(method: "POST", path: "/tabs/nope/viewport") == .notFound)
        #expect(BridgeRoute(method: "POST", path: "/window/dock/") == .dockWindow)
        #expect(BridgeRoute(method: "GET", path: "/window/dock") == .notFound)
        #expect(BridgeRoute.viewportTab(id).tabID == id)
        #expect(BridgeRoute.dockWindow.tabID == nil)

        func validate(_ method: String, _ path: String, token: String = "t") -> BridgeHTTPResponse? {
            BridgeSecurity.validate(
                request: BridgeRequest(method: method, path: path,
                                       headers: ["host": "127.0.0.1", "authorization": "Bearer \(token)"]),
                expectedToken: "t", port: 19222)
        }
        for path in ["/tabs/\(id)/viewport", "/window/dock"] {
            #expect(validate("POST", path) == nil)
            #expect(validate("POST", path, token: "x")?.status == 401)
            #expect(validate("DELETE", path)?.status == 405)
            #expect(validate("DELETE", path)?.allow == "POST")
        }
        #expect(json(call(makeHarness(), "GET", "/health"))["version"] as? String == "m6-m2")
    }

    // MARK: - POST /tabs/:id/viewport

    @Test("viewport：Autopilot 分頁 200，套用到引擎與 GET /tabs；desktop 清除")
    func viewportOK() throws {
        let h = makeHarness()
        let tab = agentTab(h.store)
        let surface = try #require(tab.surface as? FakeSurface)

        let response = call(h, "POST", "/tabs/\(tab.id)/viewport", #"{"viewport":"mobile","landscape":true}"#)
        #expect(response.status == 200)
        let body = json(response)
        #expect(body["ok"] as? Bool == true)
        #expect(body["tab_id"] as? String == tab.id.uuidString)
        #expect(body["preset"] as? String == "iphone")
        #expect(body["viewport"] as? String == tab.viewport.label)
        #expect(body["width"] as? Int == 852)
        #expect(body["height"] as? Int == 393)
        #expect(body["mobile"] as? Bool == true)
        #expect(body["landscape"] as? Bool == true)
        #expect(tab.viewport == .preset(.iphone, landscape: true))
        #expect(surface.viewportEmulations.last == tab.viewport.emulation)

        let list = try #require(try JSONSerialization.jsonObject(with: call(h, "GET", "/tabs").body)
                                as? [[String: Any]])
        #expect(list.first?["viewport"] as? String == tab.viewport.label)
        #expect(list.first?["viewportPreset"] as? String == "iphone")

        let desktop = json(call(h, "POST", "/tabs/\(tab.id)/viewport", #"{"preset":"desktop"}"#))
        #expect(desktop["viewport"] as? String == "desktop")
        #expect(desktop["mobile"] as? Bool == false)
        #expect(tab.viewport.isDesktop)
        #expect(surface.viewportEmulations.count == 2)
        #expect(surface.viewportEmulations.last == .some(nil))
    }

    @Test("viewport：resize_window 預設 true，可以關（兩種寫法）")
    func viewportResize() {
        let h = makeHarness(viewportHook: true)
        let tab = agentTab(h.store)
        let path = "/tabs/\(tab.id)/viewport"
        #expect(call(h, "POST", path, #"{"viewport":"pixel"}"#).status == 200)
        #expect(call(h, "POST", path, #"{"viewport":"pixel","resize_window":false}"#).status == 200)
        #expect(call(h, "POST", path, #"{"viewport":"pixel","resizeWindow":false}"#).status == 200)
        #expect(h.log.viewports.map(\.resize) == [true, false, false])
        #expect(h.log.viewports.allSatisfy { $0.tab == tab.id && $0.profile == .preset(.pixel) })
    }

    @Test("viewport：manual 409、不存在 404，而且甚麼都沒改")
    func viewportRejected() {
        let h = makeHarness()
        let manual = h.store.newTab(url: URL(string: "https://a.example")!)
        #expect(call(h, "POST", "/tabs/\(manual.id)/viewport", #"{"viewport":"mobile"}"#).status == 409)
        #expect(manual.viewport.isDesktop)
        #expect(call(h, "POST", "/tabs/\(UUID())/viewport", #"{"viewport":"mobile"}"#).status == 404)
    }

    @Test("viewport：壞的 body 400", arguments: [
        "", "[]", "{", "{}",
        #"{"viewport":null}"#, #"{"preset":null}"#, #"{"viewport":"mobile","preset":null}"#,
        #"{"viewport":393}"#, #"{"viewport":"nokia"}"#, #"{"viewport":"custom"}"#, #"{"viewport":"100x100"}"#,
        #"{"viewport":"mobile","landscape":null}"#, #"{"viewport":"mobile","landscape":1}"#,
        #"{"viewport":"mobile","resize_window":null}"#, #"{"viewport":"mobile","resize_window":"no"}"#,
    ])
    func viewportMalformed(body: String) {
        let h = makeHarness()
        let tab = agentTab(h.store)
        #expect(call(h, "POST", "/tabs/\(tab.id)/viewport", body).status == 400)
        #expect(tab.viewport.isDesktop)
    }

    @Test("分頁在另一個視窗（停靠的側邊視窗）也找得到")
    func tabInOtherWindow() {
        let h = makeHarness()
        _ = agentTab(h.store)
        let tab = agentTab(h.dockedStore)
        #expect(call(h, "POST", "/tabs/\(tab.id)/viewport", #"{"viewport":"ipad"}"#).status == 200)
        #expect(call(h, "GET", "/tabs/\(tab.id)/errors").status == 200)
        #expect(tab.viewport == .preset(.ipad))
    }

    // MARK: - POST /tabs

    @Test("POST /tabs 帶 viewport：201，而且在載入之前套用")
    func createWithViewport() throws {
        let h = makeHarness()
        let response = call(h, "POST", "/tabs", #"{"url":"https://m.example/","viewport":"mobile"}"#)
        #expect(response.status == 201)
        #expect(json(response)["viewportPreset"] as? String == "iphone")
        let tab = try #require(h.store.tabs.first)
        #expect(tab.viewport == .preset(.iphone))
        let surface = try #require(tab.surface as? FakeSurface)
        #expect(surface.inputLog == ["viewport:393x852", "load:https://m.example/"])

        // 不帶 viewport：完全不碰引擎。
        #expect(json(call(h, "POST", "/tabs"))["viewportPreset"] as? String == "desktop")
        #expect((h.store.tabs.last?.surface as? FakeSurface)?.viewportEmulations.isEmpty == true)
    }

    @Test("POST /tabs：只有前景分頁才調整視窗")
    func createResize() {
        let h = makeHarness(viewportHook: true)
        #expect(call(h, "POST", "/tabs", #"{"viewport":"mobile"}"#).status == 201)
        #expect(call(h, "POST", "/tabs", #"{"viewport":"mobile","background":false,"landscape":true}"#).status == 201)
        #expect(h.log.viewports.map(\.resize) == [false, true])
        #expect(h.log.viewports.last?.profile.isLandscape == true)
    }

    @Test("POST /tabs：壞的 viewport 400，不開分頁", arguments: [
        #"{"viewport":"nokia"}"#, #"{"viewport":null}"#, #"{"viewport":1}"#,
        #"{"viewport":"mobile","landscape":null}"#,
    ])
    func createMalformed(body: String) {
        let h = makeHarness()
        #expect(call(h, "POST", "/tabs", body).status == 400)
        #expect(h.store.count == 0)
    }

    // MARK: - POST /window/dock

    @Test("dock：解析（預設值、snake／camel 別名）")
    func dockParse() throws {
        let empty = try BridgeWindowDockRequest.parse(Data())
        #expect(empty == BridgeWindowDockRequest(anchorPID: nil, anchorBundleID: nil, side: .auto,
                                                 width: nil, viewport: nil,
                                                 landscape: false, newWindow: false, activate: false, url: nil))
        let full = try BridgeWindowDockRequest.parse(Data("""
            {"anchor_pid":42,"anchor_bundle_id":"com.mitchellh.ghostty","side":"left","width":480,"viewport":"ipad","landscape":true,
             "new_window":true,"activate":true,"url":"http://localhost:5173/"}
            """.utf8))
        #expect(full == BridgeWindowDockRequest(anchorPID: 42, anchorBundleID: "com.mitchellh.ghostty",
                                                side: .left, width: 480, viewport: "ipad",
                                                landscape: true, newWindow: true, activate: true,
                                                url: URL(string: "http://localhost:5173/")))
        #expect(full.profile == .preset(.ipad, landscape: true))
        let camel = try BridgeWindowDockRequest.parse(Data(#"{"anchorPID":7,"anchorBundleID":"a.b","newWindow":true}"#.utf8))
        #expect(camel.anchorPID == 7 && camel.anchorBundleID == "a.b" && camel.newWindow)
    }

    @Test("dock：壞的 body 400，不動視窗", arguments: [
        "[]", "nope",
        #"{"side":"top"}"#, #"{"side":null}"#, #"{"side":1}"#,
        #"{"width":359}"#, #"{"width":2561}"#, #"{"width":"480"}"#, #"{"width":480.5}"#,
        #"{"width":true}"#, #"{"width":null}"#,
        #"{"viewport":"nokia"}"#, #"{"viewport":null}"#,
        #"{"anchor_pid":-1}"#, #"{"anchor_pid":4294967296}"#, #"{"anchor_pid":1e300}"#, #"{"anchor_pid":null}"#,
        #"{"anchor_bundle_id":null}"#, #"{"anchor_bundle_id":42}"#, #"{"anchor_bundle_id":["a.b"]}"#,
        #"{"anchorBundleID":null}"#, #"{"anchor_bundle_id":"a.b","anchorBundleID":null}"#,
        #"{"new_window":1}"#, #"{"new_window":null}"#, #"{"activate":"yes"}"#, #"{"landscape":null}"#,
        #"{"url":"file:///etc/passwd"}"#, #"{"url":"javascript:alert(1)"}"#, #"{"url":"about:blank"}"#,
        #"{"url":""}"#, #"{"url":null}"#,
    ])
    func dockMalformed(body: String) {
        let h = makeHarness()
        #expect(call(h, "POST", "/window/dock", body).status == 400)
        #expect(h.log.docks.isEmpty)
    }

    @Test("dock：200 的形狀；沒有 url 就沒有 tab_id、不開分頁")
    func dockOK() throws {
        let h = makeHarness()
        let response = call(h, "POST", "/window/dock", #"{"width":360}"#)
        #expect(response.status == 200)
        let body = json(response)
        #expect(body["ok"] as? Bool == true)
        #expect(body["side"] as? String == "right")
        #expect(body["overlapped"] as? Bool == false)
        #expect(body["new_window"] as? Bool == false)
        #expect(body["frame"] as? [String: Double] == ["x": 808, "y": 100, "width": 393, "height": 600])
        #expect(body["tab_id"] == nil)
        #expect(h.log.docks.first?.width == 360)
        #expect(h.dockedStore.count == 0)
    }

    @Test("dock + url：在**被停靠的**視窗開前景 Autopilot 分頁，視口先套用、不再調整視窗")
    func dockURL() throws {
        let h = makeHarness()
        let existing = h.dockedStore.newTab(url: URL(string: "https://user.example")!)
        let body = json(call(h, "POST", "/window/dock",
                             #"{"url":"http://localhost:5173/","viewport":"mobile","new_window":true}"#))
        #expect(body["new_window"] as? Bool == true)
        let tab = try #require(h.dockedStore.activeTab)
        #expect(body["tab_id"] as? String == tab.id.uuidString)
        #expect(tab.control == .autopilot && tab.origin == .agent)
        #expect((tab.surface as? FakeSurface)?.inputLog == ["viewport:393x852", "load:http://localhost:5173/"])
        // 使用者原本的分頁不受影響；另一個視窗也沒有多開。
        #expect(existing.viewport.isDesktop)
        #expect(h.store.count == 0)

        let hooked = makeHarness(viewportHook: true)
        _ = call(hooked, "POST", "/window/dock", #"{"url":"http://localhost/","viewport":"mobile"}"#)
        #expect(hooked.log.viewports.map(\.resize) == [false])
    }

    @Test("dock + url：全 app 配額滿了 429，視窗不動；沒有 url 不受配額影響")
    func dockQuota() {
        let h = makeHarness()
        h.log.autopilotCount = AgentContextProvider.maxAutopilotTabs
        #expect(call(h, "POST", "/window/dock", #"{"url":"http://localhost/","new_window":true}"#).status == 429)
        #expect(h.log.docks.isEmpty)
        #expect(call(h, "POST", "/window/dock").status == 200)
    }

    @Test("dock：停靠不了 503，不開分頁")
    func dockUnavailable() {
        let h = makeHarness()
        h.server.dockWindow = { _ in nil }
        #expect(call(h, "POST", "/window/dock", #"{"url":"http://localhost/"}"#).status == 503)
        #expect(h.store.count == 0 && h.dockedStore.count == 0)
    }
}
