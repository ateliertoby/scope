import AppKit
import Foundation
import Testing

@testable import Browser
@testable import Shell

/// M5 M1：Autopilot 席位模型、多分頁定址、Handover／Takeover。
///
/// 權限邊界（誰可以關哪個分頁、manual 分頁一律 409）是這個里程碑最重要的
/// 東西，所以每一條都在**不開 socket** 的情況下經 `AgentBridgeServer.route`
/// 端到端驗一次：測的是 Agent 真正會收到的狀態碼，不只是 provider 的回傳值。
@Suite("M5 M1 Autopilot")
@MainActor
struct AutopilotTests {

    // MARK: - 夾具

    static let token = String(repeating: "cd", count: 32)
    static let port: UInt16 = 19222
    static let auth = ["host": "127.0.0.1:19222", "authorization": "Bearer \(token)"]

    private func raw(_ text: String) -> Data { Data(text.utf8) }

    private func makeStore() -> TabStore {
        TabStore(makeSurface: { FakeSurface(frame: .zero) },
                 downloadsDirectory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("scope-autopilot-\(UUID().uuidString)"))
    }

    private struct Harness {
        let store: TabStore
        let container: ContentContainerView
        let provider: AgentContextProvider
        let server: AgentBridgeServer
    }

    private func makeHarness() -> Harness {
        let store = makeStore()
        let container = ContentContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let provider = AgentContextProvider(store: store,
                                            scrolls: ScrollRegistry(),
                                            observation: { nil },
                                            window: { nil },
                                            content: { container })
        let config = BridgeConfig(enabled: false, port: 0,
                                  tokenPath: URL(fileURLWithPath: "/dev/null"),
                                  disabledReason: "test")
        let server = AgentBridgeServer(config: config) { provider }
        return Harness(store: store, container: container, provider: provider, server: server)
    }

    /// 參考型的盒子：`route` 的 completion 是 escaping 的，不可以直接改區域變數。
    private final class Box { var response: BridgeHTTPResponse? }

    private func call(_ harness: Harness, _ method: String, _ path: String,
                      body: String = "") -> BridgeHTTPResponse {
        let box = Box()
        harness.server.route(BridgeRequest(method: method, path: path, headers: Self.auth,
                                           body: Data(body.utf8))) { box.response = $0 }
        // FakeSurface 的 JS 是同步回 nil，所以每條路由都同步完成。
        guard let response = box.response else {
            Issue.record("\(method) \(path) 沒有同步回應")
            return .error(status: -1, message: "no response")
        }
        return response
    }

    private func json(_ response: BridgeHTTPResponse) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    /// `POST /tabs` 然後拿回分頁 id。
    private func createTab(_ harness: Harness, body: String = "") throws -> UUID {
        let response = call(harness, "POST", "/tabs", body: body)
        #expect(response.status == 201)
        let raw = try #require(json(response)["id"] as? String)
        return try #require(UUID(uuidString: raw))
    }

    // MARK: - TabStore

    @Test("TabStore：既有呼叫者預設 user／manual；Agent 分頁帶 agent／autopilot")
    func storeDefaults() {
        let store = makeStore()
        let user = store.newTab(url: URL(string: "https://a.example")!)
        #expect(user.origin == .user)
        #expect(user.control == .manual)

        let agent = store.newTab(url: URL(string: "https://b.example")!, select: false,
                                 origin: .agent, control: .autopilot)
        #expect(agent.origin == .agent)
        #expect(agent.control == .autopilot)
        #expect(store.activeID == user.id)
        #expect(store.tab(id: agent.id) === agent)
        #expect(store.tab(id: UUID()) == nil)

        // 直接建立的 TabModel（會話還原、重開）也維持預設。
        let model = TabModel(url: URL(string: "https://c.example")!, surface: FakeSurface(frame: .zero))
        #expect(model.origin == .user && model.control == .manual)
    }

    @Test("TabStore.setControl：只在真的變了才通知；分頁不在回 nil")
    func storeSetControl() {
        let store = makeStore()
        let tab = store.newTab(url: URL(string: "https://a.example")!)
        var notifications = 0
        store.onChange = { notifications += 1 }

        #expect(store.setControl(.autopilot, for: tab.id) === tab)
        #expect(tab.control == .autopilot)
        #expect(notifications == 1)

        #expect(store.setControl(.autopilot, for: tab.id) === tab)
        #expect(notifications == 1)

        #expect(store.setControl(.manual, for: tab.id)?.control == .manual)
        #expect(notifications == 2)

        #expect(store.setControl(.autopilot, for: UUID()) == nil)
        #expect(notifications == 2)
    }

    // MARK: - HTTP 解析

    @Test("解析：POST 帶合法 JSON body")
    func parsePostWithBody() {
        let body = #"{"url":"https://example.com","background":false}"#
        let data = raw("POST /tabs HTTP/1.1\r\nHost: 127.0.0.1:19222\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                       + body)
        guard case .complete(let request) = BridgeHTTPParser.parse(data) else {
            Issue.record("應該解析成功")
            return
        }
        #expect(request.method == "POST")
        #expect(request.path == "/tabs")
        #expect(request.body == Data(body.utf8))

        // body 還沒收完 → incomplete。
        let partial = raw("POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 20\r\n\r\n{\"url\"")
        #expect(BridgeHTTPParser.parse(partial) == .incomplete)
    }

    @Test("解析：POST 空 body（有／沒有 Content-Length）")
    func parsePostEmpty() {
        for text in [
            "POST /tabs HTTP/1.1\r\nHost: x\r\n\r\n",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n",
            "POST /tabs/\(UUID().uuidString)/release HTTP/1.1\r\nHost: x\r\n\r\n",
        ] {
            guard case .complete(let request) = BridgeHTTPParser.parse(raw(text)) else {
                Issue.record("應該解析成功：\(text.debugDescription)")
                continue
            }
            #expect(request.method == "POST")
            #expect(request.body.isEmpty)
        }
    }

    @Test("解析：POST 的 Content-Length 不合法／Transfer-Encoding／多餘 bytes → 400；超大 → 413")
    func parsePostMalformed() {
        let bad = [
            "POST /tabs HTTP/1.1\r\nHost: x\r\n\r\n{}",                                   // 沒有長度卻有 body
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: +2\r\n\r\n{}",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 2x\r\n\r\n{}",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: \r\n\r\n",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n{}",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}GET / HTTP/1.1\r\n\r\n",
            "POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\nX",
        ]
        for text in bad {
            guard case .failure(let response) = BridgeHTTPParser.parse(raw(text)) else {
                Issue.record("應該拒絕：\(text.debugDescription)")
                continue
            }
            #expect(response.status == 400, "\(text.debugDescription)")
        }

        let huge = raw("POST /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 999999\r\n\r\n")
        guard case .failure(let response) = BridgeHTTPParser.parse(huge) else {
            Issue.record("應該拒絕")
            return
        }
        #expect(response.status == 413)
    }

    @Test("解析：DELETE／GET 不可以帶 body")
    func parseDeleteRejectsBody() {
        let id = UUID().uuidString
        guard case .complete(let ok) = BridgeHTTPParser.parse(raw("DELETE /tabs/\(id) HTTP/1.1\r\nHost: x\r\n\r\n")) else {
            Issue.record("沒有 body 的 DELETE 應該解析成功")
            return
        }
        #expect(ok.method == "DELETE" && ok.body.isEmpty)

        for text in [
            "DELETE /tabs/\(id) HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}",
            "DELETE /tabs/\(id) HTTP/1.1\r\nHost: x\r\n\r\n{}",
            "DELETE /tabs/\(id) HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n",
            "GET /tabs HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}",
        ] {
            guard case .failure(let response) = BridgeHTTPParser.parse(raw(text)) else {
                Issue.record("應該拒絕：\(text.debugDescription)")
                continue
            }
            #expect(response.status == 400, "\(text.debugDescription)")
        }
    }

    // MARK: - 安全閘

    private func validate(_ method: String, _ path: String,
                          headers: [String: String] = AutopilotTests.auth) -> BridgeHTTPResponse? {
        BridgeSecurity.validate(request: BridgeRequest(method: method, path: path, headers: headers),
                                expectedToken: Self.token, port: Self.port)
    }

    @Test("安全閘：POST／DELETE 一樣先擋 Origin、Host、token，最後才看方法")
    func securityOrderForWrites() {
        let id = UUID().uuidString
        for (method, path) in [("POST", "/tabs"), ("POST", "/tabs/\(id)/release"),
                               ("DELETE", "/tabs/\(id)"), ("POST", "/active"), ("DELETE", "/pins/p001")] {
            #expect(validate(method, path, headers: Self.auth.merging(["origin": "https://evil.com"]) { $1 })?
                .status == 403, "\(method) \(path) origin")
            #expect(validate(method, path, headers: ["host": "evil.com",
                                                     "authorization": "Bearer \(Self.token)"])?
                .status == 403, "\(method) \(path) host")
            #expect(validate(method, path, headers: ["host": "127.0.0.1:19222"])?.status == 401,
                    "\(method) \(path) token")
            #expect(validate(method, path, headers: ["host": "127.0.0.1:19222",
                                                     "authorization": "Bearer wrong"])?.status == 401,
                    "\(method) \(path) wrong token")
        }
    }

    @Test("安全閘：逐路由方法白名單")
    func securityMethodAllowlist() {
        let id = UUID().uuidString
        #expect(validate("POST", "/tabs") == nil)
        #expect(validate("POST", "/tabs/\(id)/release") == nil)
        #expect(validate("DELETE", "/tabs/\(id)") == nil)
        #expect(validate("GET", "/tabs/\(id)") == nil)
        #expect(validate("GET", "/tabs/\(id)/screenshot") == nil)
        #expect(validate("PATCH", "/pins/p001") == nil)

        for (method, path) in [("POST", "/active"), ("POST", "/tabs/\(id)"), ("POST", "/tabs/nope/release"),
                               ("DELETE", "/pins/p001"), ("DELETE", "/tabs"), ("DELETE", "/tabs/nope"),
                               ("DELETE", "/tabs/\(id)/release"), ("PATCH", "/tabs/\(id)"),
                               ("PUT", "/tabs"), ("OPTIONS", "/tabs")] {
            let response = validate(method, path)
            #expect(response?.status == 405, "\(method) \(path)")
        }
        let text = String(decoding: BridgeHTTPResponse.error(status: 405, message: "x", allow: "GET, POST").serialized(),
                          as: UTF8.self)
        #expect(text.contains("Allow: GET, POST\r\n"))
    }

    @Test("回應：201 Created、409 Conflict")
    func reasonPhrases() {
        #expect(String(decoding: BridgeHTTPResponse.error(status: 201, message: "x").serialized(), as: UTF8.self)
            .hasPrefix("HTTP/1.1 201 Created\r\n"))
        #expect(String(decoding: BridgeHTTPResponse.error(status: 409, message: "x").serialized(), as: UTF8.self)
            .hasPrefix("HTTP/1.1 409 Conflict\r\n"))
    }

    // MARK: - 路由

    @Test("路由：M5 新路由；不合法的 UUID → notFound；舊路由不變")
    func routes() {
        let id = UUID()
        let s = id.uuidString
        #expect(BridgeRoute(method: "POST", path: "/tabs") == .createTab)
        #expect(BridgeRoute(method: "POST", path: "/tabs/") == .createTab)
        #expect(BridgeRoute(method: "POST", path: "/tabs/\(s)/release") == .releaseTab(id))
        #expect(BridgeRoute(method: "DELETE", path: "/tabs/\(s)") == .deleteTab(id))
        #expect(BridgeRoute(method: "GET", path: "/tabs/\(s)") == .tabContext(id))
        #expect(BridgeRoute(method: "GET", path: "/tabs/\(s.lowercased())") == .tabContext(id))
        #expect(BridgeRoute(method: "GET", path: "/tabs/\(s)/errors") == .tabErrors(id))
        #expect(BridgeRoute(method: "GET", path: "/tabs/\(s)/screenshot") == .tabScreenshot(id))

        for (method, path) in [("GET", "/tabs/not-a-uuid"), ("GET", "/tabs/\(s)x"),
                               ("GET", "/tabs/\(s)/nope"), ("GET", "/tabs/\(s)/errors/x"),
                               ("GET", "/tabs/../tabs"), ("POST", "/tabs/nope/release"),
                               ("POST", "/tabs/\(s)"), ("POST", "/active"),
                               ("DELETE", "/tabs/nope"), ("DELETE", "/tabs"), ("DELETE", "/pins/p001")] {
            #expect(BridgeRoute(method: method, path: path) == .notFound, "\(method) \(path)")
        }

        #expect(BridgeRoute(path: "/tabs") == .tabs)
        #expect(BridgeRoute(path: "/active") == .active)
        #expect(BridgeRoute(path: "/pins/p001/shot") == .pinShot("p001"))
        #expect(BridgeRoute(method: "PATCH", path: "/pins/p001") == .patchPin("p001"))
    }

    // MARK: - POST /tabs body

    @Test("POST /tabs body：空 body／{} → about:blank + 背景")
    func createTabRequestDefaults() throws {
        for body in ["", "{}"] {
            let request = try BridgeCreateTabRequest.parse(Data(body.utf8))
            #expect(request.url.absoluteString == "about:blank", "\(body)")
            #expect(request.background, "\(body)")
        }
    }

    @Test("POST /tabs body：http／https／about:blank 可以")
    func createTabRequestAccepts() throws {
        let cases: [(String, String)] = [
            ("http://localhost:3000/app", "http://localhost:3000/app"),
            ("https://example.com/a?b=1#c", "https://example.com/a?b=1#c"),
            ("HTTPS://Example.com/", "HTTPS://Example.com/"),
            ("about:blank", "about:blank"),
            ("ABOUT:blank", "about:blank"),
        ]
        for (input, expected) in cases {
            let body = try JSONSerialization.data(withJSONObject: ["url": input, "background": false])
            let request = try BridgeCreateTabRequest.parse(body)
            #expect(request.url.absoluteString == expected, "\(input)")
            #expect(request.background == false)
        }
    }

    @Test("POST /tabs body：危險 scheme、缺 host、型別不對 → 拒絕")
    func createTabRequestRejects() {
        let urls = ["file:///etc/passwd", "javascript:alert(1)", "JavaScript:alert(1)",
                    "data:text/html,<script>1</script>", "ftp://example.com/", "about:config",
                    "about:blank#x", "about:blankx", "http://", "https:///path", "example.com",
                    " https://example.com", "https://example.com/\n", "chrome://settings",
                    "view-source:https://example.com", ""]
        for url in urls {
            let body = (try? JSONSerialization.data(withJSONObject: ["url": url])) ?? Data()
            #expect(throws: BridgeCreateTabRequest.ParseError.self, "\(url.debugDescription)") {
                try BridgeCreateTabRequest.parse(body)
            }
        }
        for body in [#"{"background":1}"#, #"{"background":0}"#, #"{"background":"true"}"#,
                     #"{"background":[]}"#, #"{"url":42}"#, #"{"url":["https://a.com"]}"#,
                     "[]", "not json", "\"https://a.com\""] {
            #expect(throws: BridgeCreateTabRequest.ParseError.self, "\(body)") {
                try BridgeCreateTabRequest.parse(Data(body.utf8))
            }
        }
    }

    // MARK: - 端到端（AgentBridgeServer.route + FakeSurface）

    @Test("POST /tabs：背景分頁 201、不搶前景、隱藏掛進容器、載入網址")
    func createBackgroundTab() throws {
        let h = makeHarness()
        let user = h.store.newTab(url: URL(string: "https://user.example")!)
        h.container.show(tab: user)

        let response = call(h, "POST", "/tabs", body: #"{"url":"https://agent.example/app"}"#)
        #expect(response.status == 201)
        let body = json(response)
        #expect(body["control"] as? String == "autopilot")
        #expect(body["origin"] as? String == "agent")
        #expect(body["isActive"] as? Bool == false)
        #expect(body["index"] as? Int == 1)

        let id = try #require(UUID(uuidString: body["id"] as? String ?? ""))
        let tab = try #require(h.store.tab(id: id))
        #expect(h.store.activeID == user.id)
        #expect(tab.surface.view.superview === h.container)
        #expect(tab.surface.view.isHidden)
        #expect(tab.surface.view.frame == h.container.bounds)
        #expect(!user.surface.view.isHidden)
        #expect(h.container.installedCount == 2)
        #expect(tab.surface.currentURL?.absoluteString == "https://agent.example/app")

        // 再掛一次是冪等的。
        h.container.installHidden(tab: tab)
        #expect(h.container.subviewCount == 2)
    }

    @Test("POST /tabs：前景分頁 201、成為 active；about:blank 不另外載入")
    func createForegroundTab() throws {
        let h = makeHarness()
        _ = h.store.newTab(url: URL(string: "https://user.example")!)

        let response = call(h, "POST", "/tabs", body: #"{"background":false}"#)
        #expect(response.status == 201)
        let body = json(response)
        #expect(body["isActive"] as? Bool == true)
        #expect(body["url"] as? String == "about:blank")
        let id = try #require(UUID(uuidString: body["id"] as? String ?? ""))
        #expect(h.store.activeID == id)
        #expect(h.store.tab(id: id)?.surface.currentURL == nil)
    }

    @Test("POST /tabs：壞 body → 400，不建立分頁")
    func createTabBadBody() {
        let h = makeHarness()
        for body in [#"{"url":"file:///etc/passwd"}"#, #"{"url":"javascript:alert(1)"}"#,
                     #"{"background":"yes"}"#, "nope"] {
            #expect(call(h, "POST", "/tabs", body: body).status == 400, "\(body)")
        }
        #expect(h.store.count == 0)
    }

    @Test("GET /tabs、/tabs/:id、/tabs/:id/errors：背景分頁也讀得到")
    func readTab() throws {
        let h = makeHarness()
        let user = h.store.newTab(url: URL(string: "https://user.example")!)
        let id = try createTab(h, body: #"{"url":"https://agent.example/"}"#)
        h.provider.consoles.append(ConsoleEntry(level: "error", message: "boom", source: "s", line: 3), for: id)

        let list = call(h, "GET", "/tabs")
        #expect(list.status == 200)
        let tabs = (try? JSONSerialization.jsonObject(with: list.body) as? [[String: Any]]) ?? []
        #expect(tabs.map { $0["control"] as? String } == ["manual", "autopilot"])
        #expect(tabs.map { $0["origin"] as? String } == ["user", "agent"])

        let context = call(h, "GET", "/tabs/\(id.uuidString)")
        #expect(context.status == 200)
        #expect(json(context)["id"] as? String == id.uuidString)
        #expect(json(context)["jsAvailable"] as? Bool == false)   // FakeSurface 沒有 JS

        let errors = call(h, "GET", "/tabs/\(id.uuidString)/errors")
        #expect(errors.status == 200)
        let console = json(errors)["console"] as? [[String: Any]]
        #expect(console?.first?["message"] as? String == "boom")
        #expect(json(call(h, "GET", "/tabs/\(user.id.uuidString)/errors"))["console"] as? [Any] != nil)

        let unknown = UUID().uuidString
        #expect(call(h, "GET", "/tabs/\(unknown)").status == 404)
        #expect(call(h, "GET", "/tabs/\(unknown)/errors").status == 404)
        #expect(call(h, "GET", "/tabs/not-a-uuid").status == 404)
    }

    @Test("GET /tabs/:id/screenshot：背景 409、不存在 404；不會為截圖切換前景")
    func screenshot() throws {
        let h = makeHarness()
        let user = h.store.newTab(url: URL(string: "https://user.example")!)
        let id = try createTab(h)

        let background = call(h, "GET", "/tabs/\(id.uuidString)/screenshot")
        #expect(background.status == 409)
        #expect(String(decoding: background.body, as: UTF8.self)
            .contains("tab must be active to capture screenshot"))
        #expect(h.store.activeID == user.id)

        #expect(call(h, "GET", "/tabs/\(UUID().uuidString)/screenshot").status == 404)
        // 前景分頁走一般截圖；測試沒有視窗 → 503（與 /active/screenshot 相同）。
        #expect(call(h, "GET", "/tabs/\(user.id.uuidString)/screenshot").status == 503)
    }

    @Test("DELETE /tabs/:id：只關 agent＋autopilot；人類分頁 403；Takeover 後 409；未知 404")
    func deleteTab() throws {
        let h = makeHarness()
        let user = h.store.newTab(url: URL(string: "https://user.example")!)
        let agent = try createTab(h)

        // 人類分頁：就算被 Handover 成 autopilot 也不可以關。
        #expect(call(h, "DELETE", "/tabs/\(user.id.uuidString)").status == 403)
        h.store.setControl(.autopilot, for: user.id)
        #expect(call(h, "DELETE", "/tabs/\(user.id.uuidString)").status == 403)
        #expect(h.store.tab(id: user.id) != nil)

        #expect(call(h, "DELETE", "/tabs/\(UUID().uuidString)").status == 404)

        let ok = call(h, "DELETE", "/tabs/\(agent.uuidString)")
        #expect(ok.status == 200)
        #expect(json(ok)["ok"] as? Bool == true)
        #expect(json(ok)["id"] as? String == agent.uuidString)
        #expect(h.store.tab(id: agent) == nil)
        #expect(h.store.count == 1)

        // 已經關了：404。
        #expect(call(h, "DELETE", "/tabs/\(agent.uuidString)").status == 404)
    }

    @Test("POST /tabs/:id/release：交還控制權；之後 DELETE 409；人類 Takeover 同樣 409")
    func releaseThenDelete() throws {
        let h = makeHarness()
        _ = h.store.newTab(url: URL(string: "https://user.example")!)
        let released = try createTab(h)
        let takenOver = try createTab(h)

        let response = call(h, "POST", "/tabs/\(released.uuidString)/release")
        #expect(response.status == 200)
        #expect(json(response)["control"] as? String == "manual")
        #expect(json(response)["origin"] as? String == "agent")
        #expect(h.store.tab(id: released)?.control == .manual)
        // 冪等。
        #expect(call(h, "POST", "/tabs/\(released.uuidString)/release").status == 200)

        let conflict = call(h, "DELETE", "/tabs/\(released.uuidString)")
        #expect(conflict.status == 409)
        #expect(String(decoding: conflict.body, as: UTF8.self).contains("tab is in manual control"))
        #expect(h.store.tab(id: released) != nil)

        // 人類 Takeover（工具列／點擊／Esc 都是同一個 `setControl(.manual)`）。
        h.store.setControl(.manual, for: takenOver)
        #expect(call(h, "DELETE", "/tabs/\(takenOver.uuidString)").status == 409)

        #expect(call(h, "POST", "/tabs/\(UUID().uuidString)/release").status == 404)
    }

    @Test("DELETE 走殼層傳入的關閉流程")
    func deleteUsesCloseHook() throws {
        let store = makeStore()
        var closed: [UUID] = []
        let provider = AgentContextProvider(store: store, scrolls: ScrollRegistry(),
                                            observation: { nil }, window: { nil }, content: { nil },
                                            closeTab: { id in
                                                closed.append(id)
                                                store.close(id)
                                            })
        let info = try provider.createTab(url: URL(string: "https://agent.example")!, background: true).get()
        let id = try #require(UUID(uuidString: info.id))
        #expect(provider.deleteTab(id: id) == .success(id))
        #expect(closed == [id])
        #expect(store.count == 0)
    }

    @Test("health：版本 m6-m2")
    func health() {
        let h = makeHarness()
        #expect(json(call(h, "GET", "/health"))["version"] as? String == "m6-m2")
    }

    // MARK: - Takeover 判斷

    @Test("Takeover：Esc 吃掉；內容區點擊與頁面打字放行；其他不關事")
    func takeoverDecision() {
        func decide(_ type: NSEvent.EventType, key: UInt16 = 0, mods: NSEvent.ModifierFlags = [],
                    autopilot: Bool = true, click: Bool = false, focus: Bool = false)
            -> AutopilotTakeover.Decision {
            AutopilotTakeover.decide(type: type, keyCode: key, modifiers: mods, control: autopilot ? .autopilot : .manual,
                                     clickInContent: click, focusInContent: focus)
        }
        // Esc：不論焦點在哪都是緊急煞車。
        #expect(decide(.keyDown, key: 53) == .takeover(consume: true))
        #expect(decide(.keyDown, key: 53, mods: [.capsLock]) == .takeover(consume: true))
        #expect(decide(.keyDown, key: 53, mods: [.shift]) == .ignore)
        #expect(decide(.keyDown, key: 53, autopilot: false) == .ignore)

        // 內容區點擊：切回 manual，但事件照樣傳下去。
        #expect(decide(.leftMouseDown, click: true) == .takeover(consume: false))
        #expect(decide(.rightMouseDown, click: true) == .takeover(consume: false))
        #expect(decide(.leftMouseDown, click: false) == .ignore)     // 工具列、分頁列
        #expect(decide(.leftMouseDown, autopilot: false, click: true) == .ignore)
        #expect(decide(.leftMouseUp, click: true) == .ignore)
        #expect(decide(.mouseMoved, click: true) == .ignore)

        // 頁面打字。
        #expect(decide(.keyDown, key: 0, focus: true) == .takeover(consume: false))
        #expect(decide(.keyDown, key: 0, mods: [.shift], focus: true) == .takeover(consume: false))
        #expect(decide(.keyDown, key: 0, focus: false) == .ignore)                  // 網址欄
        #expect(decide(.keyDown, key: 17, mods: [.command], focus: true) == .ignore) // ⌘T
    }

    @Test("Takeover：hitTest 只認內容區（含裡面的子 view）")
    func takeoverHitTest() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let toolbar = NSView(frame: NSRect(x: 0, y: 200, width: 400, height: 100))
        let page = NSView(frame: content.bounds)
        content.addSubview(page)
        root.addSubview(content)
        root.addSubview(toolbar)

        func click(_ point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // `mouseEvent(windowNumber:)` 在測試裡不一定解析得到視窗（視窗沒有上螢幕），
        // 所以只在解析得到時斷言。
        let inside = try click(NSPoint(x: 100, y: 100))
        if inside.window === window {
            #expect(AutopilotTakeover.isClick(inside, inside: content))
            #expect(!AutopilotTakeover.isClick(try click(NSPoint(x: 100, y: 250)), inside: content))
        }

        #expect(!AutopilotTakeover.isFocus(in: window, inside: content))
        #expect(!AutopilotTakeover.isFocus(in: nil, inside: content))
    }

    // MARK: - 工具列

    @Test("工具列：Handover／Takeover 按鈕狀態與提示")
    func toolbarButton() {
        let toolbar = NavigationToolbarView(omnibox: OmniboxView())
        #expect(toolbar.debugAutopilotButtonState.isActive == false)
        #expect(toolbar.debugAutopilotButtonState.toolTip == "交給 Agent 駕駛（Handover）")

        toolbar.update(canGoBack: false, canGoForward: false, isLoading: false,
                       isPinModeActive: false, isObservationVisible: false, control: .autopilot)
        #expect(toolbar.debugAutopilotButtonState.isActive == true)
        #expect(toolbar.debugAutopilotButtonState.toolTip == "Agent 駕駛中 — 點擊或按 Esc 接管（Takeover）")

        var toggled = 0
        toolbar.onToggleAutopilot = { toggled += 1 }
        toolbar.update(canGoBack: false, canGoForward: false, isLoading: false,
                       isPinModeActive: false, isObservationVisible: false)
        #expect(toolbar.debugAutopilotButtonState.isActive == false)
        #expect(toggled == 0)
    }

    @Test("審查收口：中鍵與滾輪於內容區觸發 Takeover；明確 null 拒絕；405 Allow 逐路由；Autopilot 分頁配額 429")
    func reviewHardening() throws {
        // 1. 中鍵與滾輪在內容區觸發 Takeover，非內容區忽略。
        #expect(AutopilotTakeover.decide(type: .otherMouseDown, keyCode: 0, modifiers: [],
                                         control: .autopilot, clickInContent: true, focusInContent: false)
            == .takeover(consume: false))
        #expect(AutopilotTakeover.decide(type: .scrollWheel, keyCode: 0, modifiers: [],
                                         control: .autopilot, clickInContent: true, focusInContent: false)
            == .takeover(consume: false))
        #expect(AutopilotTakeover.decide(type: .scrollWheel, keyCode: 0, modifiers: [],
                                         control: .autopilot, clickInContent: false, focusInContent: false)
            == .ignore)

        // 2. POST /tabs 明確傳 null 必須回 400（不靜默回退預設值）。
        #expect(throws: BridgeCreateTabRequest.ParseError.self) {
            _ = try BridgeCreateTabRequest.parse(Data(#"{"url":null}"#.utf8))
        }
        #expect(throws: BridgeCreateTabRequest.ParseError.self) {
            _ = try BridgeCreateTabRequest.parse(Data(#"{"background":null}"#.utf8))
        }

        // 3. 405 Allow 標頭依目標路由產生。
        let rejActive = BridgeSecurity.validate(
            request: BridgeRequest(method: "POST", path: "/active",
                                   headers: ["host": "127.0.0.1:19222", "authorization": "Bearer tok"]),
            expectedToken: "tok", port: 19222)
        #expect(rejActive?.status == 405)
        #expect(rejActive?.allow == "GET")
        let serialized = String(decoding: rejActive?.serialized() ?? Data(), as: UTF8.self)
        #expect(serialized.contains("Allow: GET\r\n"))

        let rejTabs = BridgeSecurity.validate(
            request: BridgeRequest(method: "DELETE", path: "/tabs",
                                   headers: ["host": "127.0.0.1:19222", "authorization": "Bearer tok"]),
            expectedToken: "tok", port: 19222)
        #expect(rejTabs?.status == 405)
        #expect(rejTabs?.allow == "GET, POST")

        // 4. 活著的 Autopilot 分頁超過上限回 429。
        let h = makeHarness()
        for _ in 0..<AgentContextProvider.maxAutopilotTabs {
            _ = try createTab(h)
        }
        let over = call(h, "POST", "/tabs", body: "{}")
        #expect(over.status == 429)
    }
}
