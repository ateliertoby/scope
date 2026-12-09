import AppKit
import Content
import Foundation
import Testing

@testable import Browser
@testable import Shell

/// M5 M2：互動元素快照（`@e1`）、結構化動作（`POST /tabs/:id/act`）、CEF 原生輸入。
///
/// 端到端的部分一律經 `AgentBridgeServer.route`（不開 socket）：測的是 Agent
/// 真正會收到的狀態碼，以及 `FakeSurface` 真正收到的合成輸入 —— 尤其是
/// 「人類中途 Takeover 之後，點擊**沒有**送出去」。
@Suite("M5 M2 Browser Act")
@MainActor
struct BrowserActTests {

    // MARK: - 夾具

    static let token = String(repeating: "ef", count: 32)
    static let auth = ["host": "127.0.0.1:19222", "authorization": "Bearer \(token)"]

    private struct Harness {
        let store: TabStore
        let provider: AgentContextProvider
        let server: AgentBridgeServer
    }

    private func makeHarness() -> Harness {
        let store = TabStore(makeSurface: { FakeSurface(frame: NSRect(x: 0, y: 0, width: 800, height: 600)) },
                             downloadsDirectory: FileManager.default.temporaryDirectory
                                .appendingPathComponent("scope-act-\(UUID().uuidString)"))
        let container = ContentContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let provider = AgentContextProvider(store: store, scrolls: ScrollRegistry(), observation: { nil },
                                            window: { nil }, content: { container })
        provider.actErrorSettleDelay = 0  // M7：act 同步完成（newErrors 的 settle 另有測試）
        let config = BridgeConfig(enabled: false, port: 0, tokenPath: URL(fileURLWithPath: "/dev/null"),
                                  disabledReason: "test")
        let server = AgentBridgeServer(config: config) { provider }
        return Harness(store: store, provider: provider, server: server)
    }

    /// 一個 Agent 的 Autopilot 分頁（背景），回傳它與它的 `FakeSurface`。
    private func agentTab(_ h: Harness, url: String = "https://app.example/form") -> (TabModel, FakeSurface) {
        _ = h.store.newTab(url: URL(string: "https://human.example")!)
        let tab = h.store.newTab(url: URL(string: url)!, select: false, origin: .agent, control: .autopilot)
        return (tab, tab.surface as! FakeSurface)
    }

    private final class Box { var response: BridgeHTTPResponse? }

    /// 送出請求；回傳盒子（非同步路由之後才會有值）。
    private func send(_ h: Harness, _ method: String, _ path: String, body: String = "") -> Box {
        let box = Box()
        h.server.route(BridgeRequest(method: method, path: path, headers: Self.auth,
                                     body: Data(body.utf8))) { box.response = $0 }
        return box
    }

    private func call(_ h: Harness, _ method: String, _ path: String, body: String = "") -> BridgeHTTPResponse {
        guard let response = send(h, method, path, body: body).response else {
            Issue.record("\(method) \(path) 沒有同步回應")
            return .error(status: -1, message: "no response")
        }
        return response
    }

    private func act(_ h: Harness, _ id: UUID, _ body: String) -> BridgeHTTPResponse {
        call(h, "POST", "/tabs/\(id.uuidString)/act", body: body)
    }

    private func json(_ response: BridgeHTTPResponse) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    private func jsonString(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func locateJSON(x: Int = 120, y: Int = 340, disabled: Bool = false, tag: String = "input") -> String {
        jsonString(["ok": true, "x": x, "y": y, "width": 200, "height": 30, "tag": tag, "disabled": disabled])
    }

    private func isLocate(_ script: String) -> Bool {
        script.contains("__scopeRefs") && script.contains("scrollIntoView")
    }

    // MARK: - ref

    @Test("ref：@e1／e12／@e99999 合法；@e0、e-1、注入、空字串、過長一律拒絕")
    func refValidation() {
        for good in ["@e1", "e1", "e12", "@e99999", "@e10"] {
            #expect(PageSnapshotScript.isValidRef(good), "\(good)")
        }
        for bad in ["@e0", "e0", "e-1", "e1;alert(1)", "", "@", "@e", "e", "E1", "@e01", "@e123456",
                    "@@e1", " e1", "e1 ", "e1\n", "x1", "@e1a", "e１", "\"e1\""] {
            #expect(!PageSnapshotScript.isValidRef(bad), "\(bad)")
        }
        #expect(PageSnapshotScript.normalizeRef("@e7") == "e7")
        #expect(PageSnapshotScript.normalizeRef("e42") == "e42")
        #expect(PageSnapshotScript.normalizeRef("@e0") == nil)
    }

    @Test("locateExpression：不合法 ref 回 nil；key 以字串字面值嵌入；flash／clear 各自開關")
    func locateExpression() throws {
        #expect(PageSnapshotScript.locateExpression(ref: "e1;alert(1)", flash: true) == nil)
        #expect(PageSnapshotScript.locateExpression(ref: "", flash: false) == nil)

        let plain = try #require(PageSnapshotScript.locateExpression(ref: "@e3", flash: false))
        #expect(plain.contains(#"var k="e3";"#))
        #expect(plain.contains("stale ref: run snapshot again"))
        #expect(plain.contains("element not visible"))
        #expect(plain.contains(#"behavior:"instant""#))
        #expect(!plain.contains("#0a84ff"))
        #expect(!plain.contains("el.select"))

        let flash = try #require(PageSnapshotScript.locateExpression(ref: "e3", flash: true))
        #expect(flash.contains("#0a84ff") && flash.contains("pointer-events:none")
                && flash.contains("2147483647") && flash.contains("450"))

        let clear = try #require(PageSnapshotScript.locateExpression(ref: "e3", flash: false, clearInput: true))
        #expect(clear.contains("el.focus()") && clear.contains("el.select()") && clear.contains("isContentEditable"))
    }

    @Test("extractExpression：選擇器、200 上限、換掉 __scopeRefs、密碼不讀值")
    func extractExpression() {
        let js = PageSnapshotScript.extractExpression
        #expect(js.hasPrefix("(function(){") && js.hasSuffix("})()"))
        #expect(js.contains("window.__scopeRefs=refs"))
        #expect(js.contains("var MAX=200;"))
        #expect(js.contains(#"if(it==="password")return "";"#))
        #expect(js.contains(#"[contenteditable=\"\"]"#))
        #expect(js.contains(#"input:not([type=\"hidden\"])"#))
        #expect(js.contains(#"[aria-hidden="true"]"#))
        #expect(js.contains("opacity"))
    }

    // MARK: - 解析

    @Test("parseSnapshot：正常；密碼值被清空；壞元素丟掉；上限夾住")
    func parseSnapshot() throws {
        let raw = jsonString([
            "viewportWidth": 1280, "viewportHeight": 800, "scrollY": 40, "truncated": false,
            "elements": [
                ["ref": "@e1", "tag": "input", "type": "email", "label": "Email", "value": "a@b.c",
                 "placeholder": "you@example.com", "disabled": false, "x": 100, "y": 200, "width": 300, "height": 32],
                ["ref": "@e2", "tag": "input", "type": "password", "label": "Password", "value": "hunter2",
                 "disabled": false, "x": 100, "y": 250, "width": 300, "height": 32],
                ["ref": "@e3", "tag": "a", "label": String(repeating: "x", count: 500),
                 "href": "https://app.example/next", "disabled": false, "x": 10, "y": -20, "width": 50, "height": 10],
                ["ref": "e4;alert(1)", "tag": "button", "label": "bad", "x": 0, "y": 0, "width": 1, "height": 1],
                ["ref": "@e5", "tag": "input", "type": "checkbox", "label": "Agree", "checked": true,
                 "disabled": true, "x": 1, "y": 2, "width": 3, "height": 4],
                ["ref": "@e5", "tag": "button", "label": "dup", "x": 0, "y": 0, "width": 1, "height": 1],
                "not an object",
            ],
        ] as [String: Any])
        let snapshot = try #require(PageSnapshotScript.parseSnapshot(raw))
        #expect(snapshot.viewportWidth == 1280 && snapshot.viewportHeight == 800 && snapshot.scrollY == 40)
        #expect(!snapshot.truncated)
        #expect(snapshot.elements.map(\.ref) == ["@e1", "@e2", "@e3", "@e5"])
        #expect(snapshot.elements[0] == SnapshotElement(ref: "@e1", tag: "input", type: "email", label: "Email",
                                                        value: "a@b.c", placeholder: "you@example.com",
                                                        x: 100, y: 200, width: 300, height: 32))
        #expect(snapshot.elements[1].value == "", "密碼欄位的值絕不可以外洩")
        #expect(snapshot.elements[2].label.count == PageSnapshotScript.maxLabelLength)
        #expect(snapshot.elements[2].y == -20)
        #expect(snapshot.elements[3].checked == true && snapshot.elements[3].disabled)

        // 超過 200 個 → 夾住並標 truncated（頁面可以騙我們它沒截）。
        let many = (1...250).map { ["ref": "@e\($0)", "tag": "a", "label": "\($0)",
                                    "x": 0, "y": 0, "width": 1, "height": 1] as [String: Any] }
        let big = try #require(PageSnapshotScript.parseSnapshot(jsonString(["elements": many, "truncated": false])))
        #expect(big.elements.count == PageSnapshotScript.maxElements)
        #expect(big.truncated)

        for bad: String? in [nil, "", "(逾時)", "[]", "{}", #"{"elements":"x"}"#, "not json"] {
            #expect(PageSnapshotScript.parseSnapshot(bad) == nil, "\(String(describing: bad))")
        }
    }

    @Test("parseLocate：found、stale、元素不可見、壞回應")
    func parseLocate() {
        #expect(PageSnapshotScript.parseLocate(locateJSON(x: 5, y: 6, disabled: true, tag: "button"))
            == .found(LocatedElement(x: 5, y: 6, width: 200, height: 30, tag: "button", disabled: true)))
        #expect(PageSnapshotScript.parseLocate(#"{"ok":false,"error":"stale ref: run snapshot again"}"#)
            == .failed("stale ref: run snapshot again"))
        #expect(PageSnapshotScript.parseLocate(#"{"ok":false}"#) == .failed("element not found"))
        #expect(PageSnapshotScript.parseLocate(nil) == .failed("page not ready or script timed out"))
        for bad in ["", "garbage", "[]", #"{"ok":1,"x":1,"y":1,"tag":"a"}"#, #"{"ok":true}"#,
                    #"{"ok":true,"x":"1","y":2,"tag":"a"}"#] {
            guard case .failed = PageSnapshotScript.parseLocate(bad) else {
                Issue.record("應該失敗：\(bad)")
                continue
            }
        }
    }

    // MARK: - BridgeActRequest

    private func parse(_ body: String) throws -> BridgeActRequest {
        try BridgeActRequest.parse(Data(body.utf8))
    }

    private func rejects(_ body: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(throws: BridgeActRequest.ParseError.self, "\(body)", sourceLocation: sourceLocation) {
            _ = try BridgeActRequest.parse(Data(body.utf8))
        }
    }

    @Test("act body：每一種動作都解析得到")
    func actParseAll() throws {
        #expect(try parse(#"{"action":"navigate","url":"https://example.com/a?b=1"}"#)
            == .navigate(URL(string: "https://example.com/a?b=1")!))
        #expect(try parse(#"{"action":"navigate","url":"HTTP://localhost:3000"}"#).name == "navigate")
        #expect(try parse(#"{"action":"reload"}"#) == .reload)
        #expect(try parse(#"{"action":"back"}"#) == .back)
        #expect(try parse(#"{"action":"forward"}"#) == .forward)
        #expect(try parse(#"{"action":"click","ref":"@e3"}"#) == .click(ref: "@e3"))
        #expect(try parse(#"{"action":"click","ref":"e3"}"#) == .click(ref: "@e3"))
        #expect(try parse(#"{"action":"type","ref":"@e1","text":"hi"}"#)
            == .type(ref: "@e1", text: "hi", clear: false, submit: false))
        #expect(try parse(#"{"action":"type","ref":"@e1","text":"","clear":true,"submit":true}"#)
            == .type(ref: "@e1", text: "", clear: true, submit: true))
        #expect(try parse(#"{"action":"press","key":"Enter"}"#) == .press(.enter))
        #expect(try parse(#"{"action":"scroll","dy":600}"#) == .scroll(dx: 0, dy: 600, ref: nil))
        #expect(try parse(#"{"action":"scroll","dx":-50000,"dy":50000}"#) == .scroll(dx: -50000, dy: 50000, ref: nil))
        #expect(try parse(#"{"action":"scroll","ref":"@e9"}"#) == .scroll(dx: 0, dy: 0, ref: "@e9"))
        #expect(try parse(#"{"action":"wait","ms":0}"#) == .wait(ms: 0))
        #expect(try parse(#"{"action":"wait","ms":5000}"#) == .wait(ms: 5000))
        #expect(try parse(#"{"action":"wait","ms":250.0}"#) == .wait(ms: 250))
    }

    @Test("act body：navigate 只收 http(s)＋host")
    func actParseNavigateWhitelist() {
        for url in ["about:blank", "file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi",
                    "ftp://example.com", "https://", "http:///x", " https://example.com", "example.com", ""] {
            rejects(jsonString(["action": "navigate", "url": url]))
        }
        rejects(#"{"action":"navigate"}"#)
        rejects(#"{"action":"navigate","url":5}"#)
    }

    @Test("act body：type 長度上限、bool 必須是真 bool、ref 必須合法")
    func actParseType() throws {
        let max = String(repeating: "a", count: BridgeActRequest.maxTextLength)
        #expect(try parse(jsonString(["action": "type", "ref": "@e1", "text": max]))
            == .type(ref: "@e1", text: max, clear: false, submit: false))
        rejects(jsonString(["action": "type", "ref": "@e1", "text": max + "a"]))
        rejects(#"{"action":"type","ref":"@e1","text":"x","clear":1}"#)
        rejects(#"{"action":"type","ref":"@e1","text":"x","submit":"true"}"#)
        rejects(#"{"action":"type","ref":"@e1"}"#)
        rejects(#"{"action":"type","text":"x"}"#)
        rejects(#"{"action":"type","ref":"e1;alert(1)","text":"x"}"#)
        rejects(#"{"action":"type","ref":"@e1","text":5}"#)
        rejects(#"{"action":"click"}"#)
        rejects(#"{"action":"click","ref":"@e0"}"#)
        rejects(#"{"action":"click","ref":1}"#)
    }

    @Test("act body：press 白名單；scroll 界限與空動作；wait 0...5000")
    func actParseBounds() throws {
        for key in BridgeKey.allCases {
            #expect(try parse(jsonString(["action": "press", "key": key.rawValue])) == .press(key))
        }
        for key in ["enter", "F5", "Meta", "a", "Cmd+Q", ""] {
            rejects(jsonString(["action": "press", "key": key]))
        }
        rejects(#"{"action":"press"}"#)

        rejects(#"{"action":"scroll"}"#)
        rejects(#"{"action":"scroll","dx":0,"dy":0}"#)
        rejects(#"{"action":"scroll","dy":50001}"#)
        rejects(#"{"action":"scroll","dx":-50001}"#)
        rejects(#"{"action":"scroll","dy":1.5}"#)
        rejects(#"{"action":"scroll","dy":true}"#)
        rejects(#"{"action":"scroll","dy":"10"}"#)
        rejects(#"{"action":"scroll","dy":1e300}"#)

        rejects(#"{"action":"wait"}"#)
        rejects(#"{"action":"wait","ms":-1}"#)
        rejects(#"{"action":"wait","ms":5001}"#)
        rejects(#"{"action":"wait","ms":false}"#)
    }

    @Test("act body：明確 null、未知動作、未知欄位、非物件一律拒絕")
    func actParseStrict() {
        for body in [#"{"action":null}"#, #"{"action":"click","ref":null}"#,
                     #"{"action":"type","ref":"@e1","text":"x","clear":null}"#,
                     #"{"action":"wait","ms":null}"#, #"{"action":"reload","extra":null}"#,
                     #"{"action":"eval","script":"alert(1)"}"#, #"{"action":"Click","ref":"@e1"}"#,
                     #"{"action":1}"#, #"{}"#, "", "[]", "null", "not json",
                     #"{"action":"click","ref":"@e1","dy":5}"#, #"{"action":"reload","url":"https://x.y"}"#] {
            rejects(body)
        }
    }

    // MARK: - 路由與安全閘

    @Test("路由：GET /tabs/:id/snapshot、POST /tabs/:id/act；其他組合 notFound")
    func routes() {
        let id = UUID()
        let s = id.uuidString
        #expect(BridgeRoute(method: "GET", path: "/tabs/\(s)/snapshot") == .tabSnapshot(id))
        #expect(BridgeRoute(method: "GET", path: "/tabs/\(s)/snapshot/") == .tabSnapshot(id))
        #expect(BridgeRoute(method: "POST", path: "/tabs/\(s)/act") == .actTab(id))
        for (method, path) in [("GET", "/tabs/\(s)/act"), ("POST", "/tabs/\(s)/snapshot"),
                               ("POST", "/tabs/nope/act"), ("GET", "/tabs/nope/snapshot"),
                               ("POST", "/tabs/\(s)/act/x"), ("DELETE", "/tabs/\(s)/act"),
                               ("POST", "/active/act")] {
            #expect(BridgeRoute(method: method, path: path) == .notFound, "\(method) \(path)")
        }
    }

    @Test("安全閘：POST act 放行；GET act／POST snapshot 405 帶正確 Allow；Origin 與 token 照擋")
    func security() {
        let s = UUID().uuidString
        func validate(_ method: String, _ path: String, headers: [String: String] = BrowserActTests.auth)
            -> BridgeHTTPResponse? {
            BridgeSecurity.validate(request: BridgeRequest(method: method, path: path, headers: headers),
                                    expectedToken: Self.token, port: 19222)
        }
        #expect(validate("POST", "/tabs/\(s)/act") == nil)
        #expect(validate("GET", "/tabs/\(s)/snapshot") == nil)

        let getAct = validate("GET", "/tabs/\(s)/act")
        // GET 到處都過安全閘（未知路徑由路由層回 404）。
        #expect(getAct == nil)
        let postSnapshot = validate("POST", "/tabs/\(s)/snapshot")
        #expect(postSnapshot?.status == 405)
        #expect(postSnapshot?.allow == "GET")
        let putAct = validate("PUT", "/tabs/\(s)/act")
        #expect(putAct?.status == 405)
        #expect(putAct?.allow == "POST")
        let deleteAct = validate("DELETE", "/tabs/\(s)/act")
        #expect(deleteAct?.allow == "POST")

        #expect(validate("POST", "/tabs/\(s)/act",
                         headers: Self.auth.merging(["origin": "https://evil.com"]) { $1 })?.status == 403)
        #expect(validate("POST", "/tabs/\(s)/act", headers: ["host": "127.0.0.1:19222"])?.status == 401)

        #expect(String(decoding: BridgeHTTPResponse.error(status: 422, message: "x").serialized(), as: UTF8.self)
            .hasPrefix("HTTP/1.1 422 Unprocessable Entity\r\n"))
        #expect(BridgeHealth().version == "m7-m1")
        #expect(AgentBridgeServer.version == "m7-m1")
        #expect(AgentBridgeServer.connectionTimeout >= 10)
    }

    @Test("BridgeKey：鍵碼對照（CEF windows／macOS kVK／字元）")
    func keyCodes() {
        #expect(BridgeKey.enter.codes == (13, 36, 13))
        #expect(BridgeKey.tab.codes == (9, 48, 9))
        #expect(BridgeKey.escape.codes == (27, 53, 0))
        #expect(BridgeKey.backspace.codes == (8, 51, 0))
        #expect(BridgeKey.delete.codes == (46, 117, 0))
        #expect(BridgeKey.space.codes == (32, 49, 32))
        #expect(BridgeKey.arrowLeft.codes == (37, 123, 0))
        #expect(BridgeKey.arrowUp.codes == (38, 126, 0))
        #expect(BridgeKey.arrowRight.codes == (39, 124, 0))
        #expect(BridgeKey.arrowDown.codes == (40, 125, 0))
        #expect(BridgeKey.home.codes == (36, 115, 0))
        #expect(BridgeKey.end.codes == (35, 119, 0))
        #expect(BridgeKey.pageUp.codes == (33, 116, 0))
        #expect(BridgeKey.pageDown.codes == (34, 121, 0))
    }

    // MARK: - 端到端：snapshot

    @Test("GET snapshot：活分頁回元素；休眠 jsAvailable:false；未知 404；JS 失敗 jsAvailable:false")
    func snapshotEndToEnd() throws {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        surface.jsHandler = { script in
            script == PageSnapshotScript.extractExpression
                ? #"{"viewportWidth":800,"viewportHeight":600,"scrollY":0,"truncated":false,"elements":[{"ref":"@e1","tag":"button","label":"Save","disabled":false,"x":50,"y":60,"width":80,"height":30}]}"#
                : nil
        }
        let response = call(h, "GET", "/tabs/\(tab.id.uuidString)/snapshot")
        #expect(response.status == 200)
        let payload = try JSONDecoder().decode(BridgeSnapshotPayload.self, from: response.body)
        #expect(payload.tabId == tab.id.uuidString)
        #expect(payload.url == "https://app.example/form")
        #expect(payload.jsAvailable)
        #expect(payload.viewportWidth == 800)
        #expect(payload.elements == [SnapshotElement(ref: "@e1", tag: "button", label: "Save",
                                                     x: 50, y: 60, width: 80, height: 30)])
        #expect(surface.evaluatedScripts == [PageSnapshotScript.extractExpression])

        // 人類的（manual）分頁也可以讀：快照是唯讀的。
        let human = try #require(h.store.tabs.first { $0.origin == .user })
        let humanSnapshot = call(h, "GET", "/tabs/\(human.id.uuidString)/snapshot")
        #expect(humanSnapshot.status == 200)
        #expect(json(humanSnapshot)["jsAvailable"] as? Bool == false)

        // 休眠：不碰 JS。
        h.store.replaceSurface(of: tab.id, with: HibernatedSurface(url: tab.url, title: "Form"))
        let dormant = call(h, "GET", "/tabs/\(tab.id.uuidString)/snapshot")
        #expect(dormant.status == 200)
        #expect(json(dormant)["jsAvailable"] as? Bool == false)
        #expect((json(dormant)["elements"] as? [Any])?.isEmpty == true)

        #expect(call(h, "GET", "/tabs/\(UUID().uuidString)/snapshot").status == 404)
    }

    // MARK: - 端到端：act 的權限

    @Test("POST act：人類分頁 409、交還後 409、休眠 409、未知 404、壞 body 400 —— 都不碰引擎")
    func actPermissions() throws {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        let human = try #require(h.store.tabs.first { $0.origin == .user })
        let humanSurface = try #require(human.surface as? FakeSurface)

        let r1 = act(h, human.id, #"{"action":"press","key":"Enter"}"#)
        #expect(r1.status == 409)
        #expect(json(r1)["error"] as? String == "tab is in manual control")
        #expect(humanSurface.sentKeys.isEmpty)

        #expect(act(h, UUID(), #"{"action":"reload"}"#).status == 404)
        #expect(act(h, tab.id, #"{"action":"eval"}"#).status == 400)
        #expect(act(h, tab.id, "").status == 400)

        // Agent 自己交還控制權之後，同一個分頁也不可以再動。
        #expect(call(h, "POST", "/tabs/\(tab.id.uuidString)/release").status == 200)
        #expect(act(h, tab.id, #"{"action":"navigate","url":"https://evil.example"}"#).status == 409)
        #expect(surface.inputLog.isEmpty)
        #expect(surface.currentURL == nil)

        // 休眠的 Autopilot 分頁：409（沒有引擎可以操作）。
        let (sleepy, _) = agentTab(h)
        h.store.replaceSurface(of: sleepy.id, with: HibernatedSurface(url: sleepy.url, title: "Zz"))
        let r2 = act(h, sleepy.id, #"{"action":"reload"}"#)
        #expect(r2.status == 409)
        #expect(json(r2)["error"] as? String == "tab is hibernated")
    }

    // MARK: - 端到端：每一種動作

    @Test("POST act：navigate／reload／back／forward／press 直接交給 surface")
    func actSimpleActions() throws {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        let id = tab.id

        let nav = act(h, id, #"{"action":"navigate","url":"https://example.com/next"}"#)
        #expect(nav.status == 200)
        let navResult = try JSONDecoder().decode(BridgeActResult.self, from: nav.body)
        #expect(navResult == BridgeActResult(tabID: id, action: "navigate", url: "https://example.com/next"))
        #expect(surface.currentURL?.absoluteString == "https://example.com/next")

        #expect(act(h, id, #"{"action":"reload"}"#).status == 200)
        #expect(act(h, id, #"{"action":"back"}"#).status == 200)
        #expect(act(h, id, #"{"action":"forward"}"#).status == 200)
        #expect(surface.reloadCount == 1 && surface.backCount == 1 && surface.forwardCount == 1)

        let press = act(h, id, #"{"action":"press","key":"Tab"}"#)
        #expect(press.status == 200)
        #expect(json(press)["action"] as? String == "press")
        #expect(surface.sentKeys.count == 1)
        #expect(surface.sentKeys[0] == (9, 48, 9, 0))

        // 引擎未就緒 → 422，不是 200。
        surface.inputReady = false
        let notReady = act(h, id, #"{"action":"press","key":"Escape"}"#)
        #expect(notReady.status == 422)
        #expect(json(notReady)["error"] as? String == "browser not ready")
    }

    @Test("POST act click：先定位（帶光圈）再在新鮮座標點擊；停用／stale → 422 不點擊")
    func actClick() {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        var locateResult = locateJSON(x: 321, y: 123, tag: "button")
        surface.jsHandler = { [self] script in isLocate(script) ? locateResult : nil }

        let ok = act(h, tab.id, #"{"action":"click","ref":"@e4"}"#)
        #expect(ok.status == 200)
        #expect(surface.sentClicks.count == 1)
        #expect(surface.sentClicks.first.map { [$0.x, $0.y, $0.clickCount] } == [321, 123, 1])
        #expect(surface.evaluatedScripts.last == PageSnapshotScript.locateExpression(ref: "@e4", flash: true))

        locateResult = locateJSON(disabled: true, tag: "button")
        let disabled = act(h, tab.id, #"{"action":"click","ref":"@e4"}"#)
        #expect(disabled.status == 422)
        #expect(json(disabled)["error"] as? String == "element is disabled")

        locateResult = #"{"ok":false,"error":"stale ref: run snapshot again"}"#
        let stale = act(h, tab.id, #"{"action":"click","ref":"@e4"}"#)
        #expect(stale.status == 422)
        #expect(json(stale)["error"] as? String == "stale ref: run snapshot again")

        // JS 拿不到答案（逾時）→ 422。
        surface.jsHandler = nil
        #expect(act(h, tab.id, #"{"action":"click","ref":"@e4"}"#).status == 422)
        #expect(surface.sentClicks.count == 1)
    }

    @Test("POST act type：不 clear → 點擊聚焦再打字；clear＋submit → JS 全選、Backspace、打字、Enter")
    func actType() {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        surface.jsHandler = { [self] script in isLocate(script) ? locateJSON(x: 40, y: 50) : nil }

        #expect(act(h, tab.id, #"{"action":"type","ref":"@e2","text":"héllo 👋"}"#).status == 200)
        #expect(surface.inputLog == ["click:40,50", "text:héllo 👋"])
        #expect(surface.evaluatedScripts.last == PageSnapshotScript.locateExpression(ref: "@e2", flash: true))

        let before = surface.inputLog.count
        let r = act(h, tab.id, #"{"action":"type","ref":"@e2","text":"new","clear":true,"submit":true}"#)
        #expect(r.status == 200)
        #expect(json(r)["action"] as? String == "type")
        #expect(Array(surface.inputLog[before...]) == ["key:8", "text:new", "key:13"])
        #expect(surface.evaluatedScripts.last
                == PageSnapshotScript.locateExpression(ref: "@e2", flash: true, clearInput: true))
        #expect(surface.sentKeys.last.map { [$0.windowsKeyCode, $0.nativeKeyCode, Int($0.character)] } == [13, 36, 13])

        // 空字串＋clear = 清空欄位：只有 Backspace，沒有打字。
        let mark = surface.inputLog.count
        #expect(act(h, tab.id, #"{"action":"type","ref":"@e2","text":"","clear":true}"#).status == 200)
        #expect(Array(surface.inputLog[mark...]) == ["key:8"])

        // 停用的欄位：422，不打字。
        surface.jsHandler = { [self] script in isLocate(script) ? locateJSON(disabled: true) : nil }
        let count = surface.inputLog.count
        #expect(act(h, tab.id, #"{"action":"type","ref":"@e2","text":"x"}"#).status == 422)
        #expect(surface.inputLog.count == count)
    }

    @Test("POST act scroll：沒有 ref → 視口中央滾輪（正 dy＝往下）；有 ref → 先捲入再在元素上滾；只有 ref → 不滾輪")
    func actScroll() {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        surface.jsHandler = { [self] script in isLocate(script) ? locateJSON(x: 70, y: 80) : nil }

        #expect(act(h, tab.id, #"{"action":"scroll","dy":600}"#).status == 200)
        #expect(surface.sentWheels.count == 1)
        #expect(surface.sentWheels.first.map { [$0.x, $0.y, $0.deltaX, $0.deltaY] } == [400, 300, 0, -600])
        #expect(surface.evaluatedScripts.isEmpty)

        #expect(act(h, tab.id, #"{"action":"scroll","dx":-30,"dy":10,"ref":"@e5"}"#).status == 200)
        #expect(surface.sentWheels.last.map { [$0.x, $0.y, $0.deltaX, $0.deltaY] } == [70, 80, 30, -10])
        #expect(surface.evaluatedScripts.last == PageSnapshotScript.locateExpression(ref: "@e5", flash: false))

        #expect(act(h, tab.id, #"{"action":"scroll","ref":"@e5"}"#).status == 200)
        #expect(surface.sentWheels.count == 2)
        #expect(surface.evaluatedScripts.count == 2)
    }

    // MARK: - 端到端：中途 Takeover

    @Test("click／type：定位 JS 未回來之前人類 Takeover → 409，絕不送出點擊或文字")
    func takeoverDuringLocate() throws {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        surface.deferJS = true

        let click = send(h, "POST", "/tabs/\(tab.id.uuidString)/act", body: #"{"action":"click","ref":"@e1"}"#)
        let type = send(h, "POST", "/tabs/\(tab.id.uuidString)/act",
                        body: #"{"action":"type","ref":"@e1","text":"secret"}"#)
        #expect(click.response == nil && type.response == nil)
        #expect(surface.pendingJS.count == 2)

        h.store.setControl(.manual, for: tab.id)
        surface.resolveNextJS(locateJSON())
        surface.resolveNextJS(locateJSON())

        let clickResponse = try #require(click.response)
        #expect(clickResponse.status == 409)
        #expect(json(clickResponse)["error"] as? String == "aborted: user took over")
        #expect(try #require(type.response).status == 409)
        #expect(surface.sentClicks.isEmpty)
        #expect(surface.sentTexts.isEmpty)
        #expect(surface.inputLog.isEmpty)
    }

    @Test("click：定位途中分頁被休眠 → 409；分頁被關 → 404")
    func surfaceChangedDuringLocate() throws {
        let h = makeHarness()
        let (tab, surface) = agentTab(h)
        surface.deferJS = true
        let box = send(h, "POST", "/tabs/\(tab.id.uuidString)/act", body: #"{"action":"click","ref":"@e1"}"#)
        h.store.replaceSurface(of: tab.id, with: HibernatedSurface(url: tab.url, title: "Zz"))
        surface.resolveNextJS(locateJSON())
        #expect(try #require(box.response).status == 409)
        #expect(surface.sentClicks.isEmpty)

        let (other, otherSurface) = agentTab(h)
        otherSurface.deferJS = true
        let closed = send(h, "POST", "/tabs/\(other.id.uuidString)/act", body: #"{"action":"click","ref":"@e1"}"#)
        h.store.close(other.id)
        otherSurface.resolveNextJS(locateJSON())
        #expect(try #require(closed.response).status == 404)
        #expect(otherSurface.sentClicks.isEmpty)
    }

    @Test("wait：等足時間才回 200；等待期間人類 Takeover → 409")
    func actWait() async throws {
        let h = makeHarness()
        let (tab, _) = agentTab(h)

        let start = Date()
        let ok = send(h, "POST", "/tabs/\(tab.id.uuidString)/act", body: #"{"action":"wait","ms":60}"#)
        #expect(ok.response == nil, "wait 不可以同步回應")
        try await waitFor { ok.response != nil }
        #expect(Date().timeIntervalSince(start) >= 0.05)
        #expect(ok.response?.status == 200)
        #expect(json(try #require(ok.response))["action"] as? String == "wait")

        let aborted = send(h, "POST", "/tabs/\(tab.id.uuidString)/act", body: #"{"action":"wait","ms":60}"#)
        h.store.setControl(.manual, for: tab.id)
        try await waitFor { aborted.response != nil }
        #expect(aborted.response?.status == 409)
        #expect(json(try #require(aborted.response))["error"] as? String == "aborted: user took over")
    }

    /// 讓出主執行緒直到條件成立（最多 2 秒）。
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "等不到")
    }
}
