import AppKit
import Content
import Foundation
import JavaScriptCore
import Testing

@testable import Browser
@testable import Shell

/// M7 M2：`inspect`（元素版面診斷）、`audit`（網站體檢）、`storage`（storage／cookie 摘要）。
///
/// 頁面腳本先經 JavaScriptCore 做**語法檢查**（Swift 字串裡的 JS 跳脫寫錯，只有在真引擎裡才會爆），
/// 能在假的 `window`／`document` 上跑的路徑（stale ref、壞 selector、storage）直接跑一次。
/// 端到端一律經 `AgentBridgeServer.route`（不開 socket）。
@Suite("M7 M2 inspect／audit／storage")
@MainActor
struct DevToolsInspectAuditTests {

    static let token = String(repeating: "ab", count: 32)
    static let auth = ["host": "127.0.0.1:19222", "authorization": "Bearer \(token)"]

    // MARK: - JS 小工具

    /// `expression` 在 JavaScriptCore 裡能不能編譯（不執行）。
    private func compiles(_ expression: String) -> Bool {
        let context = JSContext()!
        var failed = false
        context.exceptionHandler = { _, _ in failed = true }
        context.setObject(expression, forKeyedSubscript: "src" as NSString)
        context.evaluateScript("new Function('return ' + src);")
        return !failed
    }

    /// 在假的全域環境（`prelude`）裡執行 `expression`，回傳它的字串結果。
    private func run(_ expression: String, prelude: String) -> String? {
        let context = JSContext()!
        context.evaluateScript("var window = this; \(prelude)")
        return context.evaluateScript(expression)?.toString()
    }

    private func json(_ raw: String?) -> [String: Any] {
        (raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]) ?? [:]
    }

    // MARK: - inspect：query 與腳本

    @Test("inspect query：ref／selector 擇一、正規化 @eN、壞 ref／空值／太長的 selector 400")
    func inspectQuery() throws {
        #expect(try BridgeInspectTarget.parse(["ref": "e3"]) == .ref("@e3"))
        #expect(try BridgeInspectTarget.parse(["ref": "@e12"]) == .ref("@e12"))
        #expect(try BridgeInspectTarget.parse(["selector": " .card > button "]) == .selector(".card > button"))
        #expect(try BridgeInspectTarget.parse(["ref": "", "selector": "#x"]) == .selector("#x"))
        let long = String(repeating: "a", count: BridgeInspectTarget.maxSelectorLength + 1)
        for bad: [String: String] in [[:], ["ref": ""], ["selector": "  "], ["ref": "@e0"], ["ref": "x1"],
                                      ["ref": "@e1\"];alert(1)//"], ["ref": "@e1", "selector": ".a"],
                                      ["selector": long]] {
            #expect(throws: BridgeBodyError.self, "\(bad)") { try BridgeInspectTarget.parse(bad) }
        }
    }

    @Test("inspect 腳本：語法正確；ref／selector 以 JSON 字面值嵌入；不捲動、不聚焦")
    func inspectExpression() throws {
        let byRef = try #require(PageInspectScript.expression(for: .ref("@e7")))
        #expect(compiles(byRef))
        #expect(byRef.contains(#"var k="e7""#) && byRef.contains("__scopeRefs"))
        let nasty = #"a[title="x\"y"]</script>"#
        let bySelector = try #require(PageInspectScript.expression(for: .selector(nasty)))
        #expect(compiles(bySelector))
        #expect(bySelector.contains(PageSnapshotScript.jsStringLiteral(nasty)))
        for script in [byRef, bySelector] {
            #expect(!script.contains("scrollIntoView") && !script.contains(".focus("))
            #expect(script.contains("elementFromPoint"))
            for key in PageInspectScript.styleKeys { #expect(script.contains("\(key):1"), "\(key)") }
        }
        #expect(PageInspectScript.expression(for: .ref("bogus")) == nil)
        #expect(PageInspectScript.expression(for: .selector("")) == nil)
    }

    @Test("inspect 腳本實跑：stale ref、壞 selector、沒有符合的元素")
    func inspectRunsFailures() {
        let stale = run(PageInspectScript.expression(for: .ref("@e2"))!, prelude: "")
        #expect(PageInspectScript.parse(stale) == .failure("stale ref: run snapshot again"))
        let detached = run(PageInspectScript.expression(for: .ref("@e2"))!,
                           prelude: "window.__scopeRefs = {e2: {isConnected: false}};")
        #expect(PageInspectScript.parse(detached).error == "stale ref: run snapshot again")

        let throwing = "var document = {querySelector: function(){ throw new SyntaxError('bad ##'); }};"
        let invalid = PageInspectScript.parse(run(PageInspectScript.expression(for: .selector("##"))!,
                                                  prelude: throwing))
        #expect(!invalid.found && invalid.error == "invalid selector: bad ##")
        let none = run(PageInspectScript.expression(for: .selector(".nope"))!,
                       prelude: "var document = {querySelector: function(){ return null; }};")
        #expect(PageInspectScript.parse(none).error == "no element matches selector")
    }

    static let inspectSample = #"""
    {"found":true,"tag":"button","id":"buy","classes":["btn","btn-primary"],"role":null,
     "text":"Buy now","dataSrc":"src/App.tsx:42:7",
     "rect":{"x":10.25,"y":-20,"width":120,"height":40.04},
     "boxModel":{"margin":{"top":8,"right":16,"bottom":8,"left":16},
                 "padding":{"top":4,"right":4,"bottom":4,"left":4},
                 "border":{"top":1,"right":2,"bottom":3,"left":4}},
     "styles":{"display":"inline-flex","zIndex":"auto","pointerEvents":"auto","evil":"x","opacity":1},
     "parents":["div.card [flex, relative, overflow:hidden]","main#app [grid]","a","b","c","d","e","f"],
     "visible":true,"inViewport":true,
     "coveredBy":"div#modal.overlay (position:fixed, z-index:1000)"}
    """#

    @Test("inspect 解析：box model、styles 白名單、parents 上限、coveredBy；壞回應與 found:false")
    func inspectParse() throws {
        let p = PageInspectScript.parse(Self.inspectSample)
        #expect(p.found && p.error == nil && p.tag == "button" && p.id == "buy")
        #expect(p.classes == ["btn", "btn-primary"] && p.role == nil && p.text == "Buy now")
        #expect(p.dataSrc == "src/App.tsx:42:7")
        #expect(p.rect == InspectRect(x: 10.3, y: -20, width: 120, height: 40))
        let box = try #require(p.boxModel)
        #expect(box.margin.shorthand == "8px 16px" && box.padding.shorthand == "4px")
        #expect(box.border.shorthand == "1px 2px 3px 4px")
        #expect(InspectEdges(top: 1, right: 2, bottom: 3, left: 2).shorthand == "1px 2px 3px")
        #expect(InspectEdges(top: 0.5, right: 0, bottom: 0.5, left: 0).shorthand == "0.5px 0px")
        // 只收白名單、只收字串。
        #expect(p.styles == ["display": "inline-flex", "zIndex": "auto", "pointerEvents": "auto"])
        #expect(p.parents.count == PageInspectScript.maxParents && p.parents[0].hasPrefix("div.card [flex"))
        #expect(p.visible && p.inViewport)
        #expect(p.coveredBy == "div#modal.overlay (position:fixed, z-index:1000)")

        let long = String(repeating: "x", count: 500)
        let clipped = PageInspectScript.parse(#"{"found":true,"tag":"p","text":"\#(long)","visible":false}"#)
        #expect(clipped.text.count == PageInspectScript.maxTextLength && !clipped.visible && clipped.coveredBy == nil)

        #expect(PageInspectScript.parse(#"{"found":false,"error":"no element matches selector"}"#)
                == .failure("no element matches selector"))
        #expect(PageInspectScript.parse(nil).found == false)
        #expect(PageInspectScript.parse("nonsense").error == "unexpected response from page")
        #expect(PageInspectScript.parse(#"{"found":true}"#).error == "unexpected response from page")
        #expect(PageInspectScript.parse(#"{"found":"yes","tag":"a"}"#).found == false)
    }

    @Test("inspect JSON：分頁資訊與元素欄位攤平在同一層，可往返")
    func inspectEncoding() throws {
        let tab = UUID()
        let payload = BridgeInspectPayload(tabID: tab, url: "https://a.example/", target: .ref("@e3"),
                                           element: PageInspectScript.parse(Self.inspectSample))
        let body = BridgeHTTPResponse.json(body: payload).body
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["tabId"] as? String == tab.uuidString && object["target"] as? String == "@e3")
        #expect(object["found"] as? Bool == true && object["tag"] as? String == "button")
        #expect((object["boxModel"] as? [String: Any])?["margin"] is [String: Any])
        #expect(object["element"] == nil)
        #expect(try JSONDecoder().decode(BridgeInspectPayload.self, from: body) == payload)
    }

    // MARK: - audit

    static let auditSample = #"""
    {"vitals":{"domContentLoadedMS":412.34,"loadMS":980.1,"fcpMS":350,"lcpMS":1210.5,"cls":0.123456,
               "longTaskCount":3,"longTaskMaxMS":187.2},
     "dom":{"nodeCount":1532,"viewportWidth":390,"viewportHeight":844,"scrollWidth":512,"scrollHeight":3000,
            "overflowingElements":["div#hero.banner (+122px)","table.data (+40px)"],
            "brokenImages":[{"src":"https://cdn.example/a.png?token=s3cr3t&w=2","alt":"A"},
                            {"src":"data:image/png;base64,AAAAAAAA","alt":""},
                            {"src":"","alt":"logo"},{"src":"","alt":""}],
            "missingAltCount":4,"emptyButtonCount":2,"emptyButtons":["button.icon","div.close"]}}
    """#

    @Test("audit 腳本：語法正確、只讀（不改 DOM）")
    func auditExpression() {
        let script = PageAuditScript.expression
        #expect(compiles(script))
        #expect(script.contains("first-contentful-paint") && script.contains("largest-contentful-paint"))
        #expect(script.contains("layout-shift") && script.contains("hadRecentInput") && script.contains("longtask"))
        #expect(script.contains("naturalWidth===0") && script.contains("aria-label"))
        for write in ["appendChild", "removeChild", "setAttribute", "innerHTML=", "scrollTo"] {
            #expect(!script.contains(write), "\(write)")
        }
    }

    @Test("audit 腳本實跑：observer-only 的類型不經 getEntriesByType（否則頁面 console 多三條 deprecated 警告）")
    func auditEntrySources() throws {
        let prelude = """
        var timelineCalls = [], observeCalls = [], disconnects = 0;
        var buffered = {
          "largest-contentful-paint": [{startTime: 300}, {startTime: 1210.46}],
          "layout-shift": [{value: 0.1, hadRecentInput: false}, {value: 0.5, hadRecentInput: true},
                           {value: 0.02345, hadRecentInput: false}],
          "longtask": [{duration: 60}, {duration: 187.2}, {duration: 75}]
        };
        var performance = { getEntriesByType: function(t){
          timelineCalls.push(t);
          if (t === "navigation") return [{domContentLoadedEventEnd: 412.3, loadEventEnd: 980.1}];
          if (t === "paint") return [{name: "first-paint", startTime: 200}, {name: "first-contentful-paint", startTime: 350}];
          return [];
        } };
        function PerformanceObserver(callback){ this.records = []; }
        PerformanceObserver.supportedEntryTypes = ["largest-contentful-paint", "layout-shift", "longtask", "navigation", "paint"];
        PerformanceObserver.prototype.observe = function(o){
          observeCalls.push(o); if (o.buffered) this.records = buffered[o.type] || []; };
        PerformanceObserver.prototype.takeRecords = function(){ var r = this.records; this.records = []; return r; };
        PerformanceObserver.prototype.disconnect = function(){ disconnects++; };
        var root = {clientWidth: 800, clientHeight: 600, scrollWidth: 800, scrollHeight: 600};
        var document = { documentElement: root, body: root, images: [],
          getElementsByTagName: function(){ return []; }, querySelectorAll: function(){ return []; } };
        """
        // 連同呼叫紀錄一起帶出來：`run` 只回傳一個字串。
        let recorded = json(run("""
        (function(){ var raw = \(PageAuditScript.expression);
          return JSON.stringify({raw: raw, timeline: timelineCalls, observed: observeCalls, disconnects: disconnects}); })()
        """, prelude: prelude))

        let timeline = try #require(recorded["timeline"] as? [String])
        #expect(timeline.sorted() == ["navigation", "paint"])

        let observed = try #require(recorded["observed"] as? [[String: Any]])
        #expect(observed.compactMap { $0["type"] as? String }.sorted()
                == ["largest-contentful-paint", "layout-shift", "longtask"])
        #expect(observed.allSatisfy { $0["buffered"] as? Bool == true && $0.count == 2 })
        #expect(recorded["disconnects"] as? Int == 3)

        let result = try #require(PageAuditScript.parse(recorded["raw"] as? String))
        #expect(result.vitals == AuditVitals(domContentLoadedMS: 412.3, loadMS: 980.1, fcpMS: 350, lcpMS: 1210.5,
                                             cls: 0.1235, longTaskCount: 3, longTaskMaxMS: 187.2))
    }

    @Test("audit 解析：vitals、溢出（Swift 重算）、壞圖脫敏、缺 alt、空按鈕")
    func auditParse() throws {
        let result = try #require(PageAuditScript.parse(Self.auditSample))
        #expect(result.vitals == AuditVitals(domContentLoadedMS: 412.3, loadMS: 980.1, fcpMS: 350, lcpMS: 1210.5,
                                             cls: 0.1235, longTaskCount: 3, longTaskMaxMS: 187.2))
        let dom = result.dom
        #expect(dom.nodeCount == 1532 && dom.viewportWidth == 390 && dom.scrollWidth == 512)
        #expect(dom.horizontalOverflow)
        #expect(dom.overflowingElements == ["div#hero.banner (+122px)", "table.data (+40px)"])
        #expect(dom.brokenImages == ["https://cdn.example/a.png?token=[REDACTED]&w=2", "data:image/png,…",
                                     #"alt="logo""#])
        #expect(dom.missingAltCount == 4 && dom.emptyButtonCount == 2 && dom.emptyButtons == ["button.icon", "div.close"])

        // 頁面說謊：`horizontalOverflow` 一律由 Swift 重算；負數與非有限值歸零／丟掉。
        let lying = try #require(PageAuditScript.parse(#"""
        {"vitals":{"fcpMS":-5,"cls":"x","longTaskCount":-2,"lcpMS":null},
         "dom":{"nodeCount":10,"viewportWidth":400,"scrollWidth":401,"horizontalOverflow":true,
                "brokenImages":"nope","overflowingElements":[1,"ok"]}}
        """#))
        #expect(lying.vitals == AuditVitals())
        #expect(!lying.dom.horizontalOverflow && lying.dom.brokenImages.isEmpty && lying.dom.overflowingElements == ["ok"])
        #expect(PageAuditScript.parse(nil) == nil && PageAuditScript.parse(#"{"vitals":{}}"#) == nil)
    }

    @Test("audit 資源與錯誤數：由觀測層樣本與 errors 端點同一份資料算出")
    func auditResourcesAndErrors() {
        let id = UUID()
        #expect(BridgeAuditResources(resource: nil, network: nil) == nil)
        let resource = TabResource(id: id, title: "t", cpuPercent: 12.345, footprintBytes: 157_286_400,
                                   processCount: 1, isShared: true, state: .ok)
        let network = TabNetwork(id: id, title: "t", bytes: 2_048_000, requestCount: 42, thirdPartyBytes: 0,
                                 thirdPartyRequestCount: 0, unknownByteRequests: 0, bytesByType: [:], origins: [],
                                 otherOriginBytes: 0, overflowBytes: 0, hiddenOriginCount: 0)
        #expect(BridgeAuditResources(resource: resource, network: network)
                == BridgeAuditResources(cpuPercent: 12.3, rssMB: 150, sharedProcess: true,
                                        networkBytes: 2_048_000, requestCount: 42))
        #expect(BridgeAuditResources(resource: nil, network: network)?.cpuPercent == nil)

        let errors = BridgeErrorsPayload(
            tabID: id, url: "u",
            console: [ConsoleEntry(level: "error", message: "a", source: "", line: 0),
                      ConsoleEntry(level: "warning", message: "b", source: "", line: 0),
                      ConsoleEntry(level: "error", message: "c", source: "", line: 0)],
            network: [FailedRequestEntry(url: "u", type: "xhr", httpStatus: 500, durationMS: 1)])
        #expect(BridgeAuditErrors(errors) == BridgeAuditErrors(consoleErrors: 2, consoleWarnings: 1, failedRequests: 1))
    }

    // MARK: - storage

    @Test("storage 腳本實跑：key、UTF-8 bytes、SecurityError 不炸")
    func storageRuns() throws {
        #expect(compiles(PageStorageScript.expression))
        let prelude = """
        function Store(d){ var k = Object.keys(d); this.length = k.length;
          this.key = function(i){ return k[i]; }; this.getItem = function(x){ return d[x]; }; }
        window.localStorage = new Store({theme: "dark", authToken: "eyJhbGciOi.eyJzdWIi.sig", cart: "[1,2]"});
        Object.defineProperty(window, "sessionStorage", { get: function(){
          var e = new Error("denied"); e.name = "SecurityError"; throw e; } });
        """
        let result = try #require(PageStorageScript.parse(run(PageStorageScript.expression, prelude: prelude)))
        let local = result.localStorage
        #expect(local.available && local.count == 3 && !local.truncated)
        #expect(local.items.map(\.key) == ["theme", "authToken", "cart"])
        #expect(local.items[0] == StorageItem(key: "theme", bytes: 4, preview: "dark", redacted: false))
        #expect(local.items[1] == StorageItem(key: "authToken", bytes: 23, preview: nil, redacted: true))
        #expect(local.totalBytes == 32)
        #expect(result.sessionStorage == StorageArea(available: false, error: "SecurityError"))
    }

    @Test("storage 脫敏：敏感 key 沒有 preview；值裡的 JSON 欄位（含被截斷的）與 JWT 也遮")
    func storageRedaction() {
        #expect(PageStorageScript.item(key: "session_id", bytes: 9, rawPreview: "abc").preview == nil)
        #expect(PageStorageScript.item(key: "api_key", bytes: 9, rawPreview: "abc").redacted)
        let json = PageStorageScript.item(key: "user", bytes: 99,
                                          rawPreview: #"{"name":"amy","access_token":"zzz","n":1}"#)
        #expect(json.preview == #"{"name":"amy","access_token":"[REDACTED]","n":1}"# && !json.redacted)
        // 秘密在 80 字之後被截斷也不可以漏出開頭。
        let padding = String(repeating: "p", count: 60)
        let cut = PageStorageScript.item(key: "state", bytes: 2000,
                                         rawPreview: #"{"pad":"\#(padding)","password":"hunter2hunter2"#)
        #expect(cut.preview?.contains("hunter") == false)
        #expect(PageStorageScript.item(key: "user", bytes: 99, rawPreview: "eyJhbGciOi.eyJzdWIi.sig").preview
                == DevToolsRedaction.placeholder)
        let long = PageStorageScript.item(key: "notes", bytes: 500, rawPreview: String(repeating: "n", count: 500))
        #expect(long.preview?.count == PageStorageScript.maxPreviewLength)
        #expect(PageStorageScript.item(key: "lines", bytes: 3, rawPreview: "a\nb").preview == "a b")
    }

    @Test("cookie：params 只給 http(s)；解析只取中繼資料，絕不含 value")
    func cookies() throws {
        #expect(PageStorageScript.cookieParams(for: URL(string: "https://app.example/x?y=1")!)
                == #"{"urls":["https:\/\/app.example\/x?y=1"]}"#)
        #expect(PageStorageScript.cookieParams(for: URL(string: "about:blank")!) == nil)
        #expect(PageStorageScript.cookieParams(for: URL(string: "file:///etc/hosts")!) == nil)

        let raw = #"""
        {"cookies":[{"name":"sid","value":"TOPSECRET","domain":".app.example","path":"/","expires":-1,"size":13,
                     "httpOnly":true,"secure":true,"session":true,"sameSite":"Lax"},
                    {"name":"prefs","value":"SECRET2","domain":"app.example","path":"/a","expires":1893456000.5,
                     "size":12,"httpOnly":false,"secure":false,"session":false},
                    {"value":"no-name"}]}
        """#
        let cookies = try #require(PageStorageScript.parseCookies(raw))
        #expect(cookies == [
            CookieInfo(name: "sid", domain: ".app.example", path: "/", size: 13, httpOnly: true, secure: true,
                       sameSite: "Lax", session: true, expires: nil),
            CookieInfo(name: "prefs", domain: "app.example", path: "/a", size: 12, httpOnly: false, secure: false,
                       sameSite: nil, session: false, expires: 1_893_456_000.5),
        ])
        let encoded = String(decoding: BridgeHTTPResponse.json(body: cookies).body, as: UTF8.self)
        #expect(!encoded.contains("TOPSECRET") && !encoded.contains("SECRET2") && !encoded.contains("\"value\""))
        #expect(PageStorageScript.parseCookies(nil) == nil && PageStorageScript.parseCookies("{}") == nil)
    }

    // MARK: - 路由

    @Test("路由：inspect／audit／storage（active 與 tabs/:id）；只收 GET")
    func routes() {
        let id = UUID()
        let base = "/tabs/\(id.uuidString)"
        #expect(BridgeRoute(path: "/active/inspect") == .activeInspect)
        #expect(BridgeRoute(path: "/active/audit/") == .activeAudit)
        #expect(BridgeRoute(path: "/active/storage") == .activeStorage)
        #expect(BridgeRoute(path: base + "/inspect") == .tabInspect(id))
        #expect(BridgeRoute(path: base + "/audit") == .tabAudit(id))
        #expect(BridgeRoute(path: base + "/storage") == .tabStorage(id))
        #expect(BridgeRoute(path: base + "/storage").tabID == id && BridgeRoute.activeAudit.tabID == nil)
        #expect(BridgeRoute(path: "/tabs/nope/audit") == .notFound)
        #expect(BridgeRoute(path: base + "/inspect/x") == .notFound)
        for method in ["POST", "PATCH", "DELETE"] {
            #expect(BridgeRoute(method: method, path: base + "/storage") == .notFound)
        }
        #expect(BridgeRoute.allowedMethods(for: base + "/inspect") == "GET")
        #expect(BridgeHealth().version == "m7-m2" && AgentBridgeServer.version == "m7-m2")
    }

    // MARK: - 端到端（provider + server，不開 socket）

    private struct Harness {
        let store: TabStore
        let provider: AgentContextProvider
        let server: AgentBridgeServer
    }

    private func makeHarness() -> Harness {
        let store = TabStore(makeSurface: { FakeSurface(frame: NSRect(x: 0, y: 0, width: 800, height: 600)) },
                             downloadsDirectory: FileManager.default.temporaryDirectory
                                .appendingPathComponent("scope-inspect-\(UUID().uuidString)"))
        let provider = AgentContextProvider(store: store, scrolls: ScrollRegistry(), observation: { nil },
                                            window: { nil }, content: { nil })
        let config = BridgeConfig(enabled: false, port: 0, tokenPath: URL(fileURLWithPath: "/dev/null"),
                                  disabledReason: "test")
        return Harness(store: store, provider: provider, server: AgentBridgeServer(config: config) { provider })
    }

    private func tab(_ h: Harness, url: String = "https://app.example/") -> (TabModel, FakeSurface) {
        let tab = h.store.newTab(url: URL(string: url)!, select: true)
        let surface = tab.surface as! FakeSurface
        surface.onDevToolsEvent = { [weak surface] method, params in
            guard let surface else { return }
            h.provider.noteDevToolsEvent(surface, method: method, params: params)
        }
        return (tab, surface)
    }

    private final class Box { var response: BridgeHTTPResponse? }

    private func get(_ h: Harness, _ path: String,
                     query: [String: String] = [:]) -> (status: Int, json: [String: Any]) {
        let box = Box()
        h.server.route(BridgeRequest(method: "GET", path: path, queryItems: query, headers: Self.auth,
                                     body: Data())) { box.response = $0 }
        guard let response = box.response else {
            Issue.record("GET \(path) 沒有同步回應")
            return (-1, [:])
        }
        return (response.status, (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:])
    }

    @Test("GET inspect：ref 與 selector、active 與指定分頁、found:false 是 200、400／404／503")
    func inspectEndpoint() throws {
        let empty = makeHarness()
        #expect(get(empty, "/active/inspect", query: ["ref": "@e1"]).status == 503)

        let h = makeHarness()
        let (tab, surface) = tab(h)
        surface.jsHandler = { script in
            script.contains("querySelector(\".missing\")")
                ? #"{"found":false,"error":"no element matches selector"}"#
                : Self.inspectSample
        }
        let path = "/tabs/\(tab.id.uuidString)/inspect"
        let byRef = get(h, path, query: ["ref": "e3"])
        #expect(byRef.status == 200 && byRef.json["target"] as? String == "@e3")
        #expect(byRef.json["found"] as? Bool == true && byRef.json["coveredBy"] is String)
        #expect(surface.evaluatedScripts.last?.contains(#"var k="e3""#) == true)

        let bySelector = get(h, "/active/inspect", query: ["selector": ".missing"])
        #expect(bySelector.status == 200 && bySelector.json["found"] as? Bool == false)
        #expect(bySelector.json["error"] as? String == "no element matches selector")
        #expect(bySelector.json["tabId"] as? String == tab.id.uuidString)

        let before = surface.evaluatedScripts.count
        #expect(get(h, path).status == 400)
        #expect(get(h, path, query: ["ref": "@e1", "selector": ".a"]).status == 400)
        #expect(get(h, path, query: ["ref": "nope"]).status == 400)
        #expect(surface.evaluatedScripts.count == before)
        #expect(get(h, "/tabs/\(UUID().uuidString)/inspect", query: ["ref": "@e1"]).status == 404)

        // JS 答不出來（頁面未就緒）：200 + found:false + 原因。
        surface.jsHandler = nil
        let timeout = get(h, path, query: ["selector": "#x"])
        #expect(timeout.status == 200 && timeout.json["found"] as? Bool == false && timeout.json["error"] is String)
    }

    @Test("GET audit：頁面指標 + 錯誤數；休眠分頁 jsAvailable:false 但仍有錯誤數；404")
    func auditEndpoint() throws {
        let h = makeHarness()
        let (tab, surface) = tab(h)
        surface.jsHandler = { $0.contains("first-contentful-paint") ? Self.auditSample : nil }
        h.provider.noteConsole(surface, level: "error", message: "boom", source: "a.js", line: 1)
        h.provider.noteConsole(surface, level: "warning", message: "meh", source: "a.js", line: 2)
        surface.emitDevTools("Network.requestWillBeSent", [
            "requestId": "9", "loaderId": "L1", "type": "Fetch", "timestamp": 1.0, "wallTime": 1.0,
            "request": ["url": "https://api.example/x", "method": "GET", "headers": [String: String]()],
        ])
        surface.emitDevTools("Network.loadingFailed", ["requestId": "9", "timestamp": 2.0,
                                                       "type": "Fetch", "errorText": "net::ERR_FAILED"])

        let audit = get(h, "/tabs/\(tab.id.uuidString)/audit")
        #expect(audit.status == 200 && audit.json["jsAvailable"] as? Bool == true)
        let vitals = try #require(audit.json["vitals"] as? [String: Any])
        #expect(vitals["lcpMS"] as? Double == 1210.5 && vitals["longTaskCount"] as? Int == 3)
        let dom = try #require(audit.json["dom"] as? [String: Any])
        #expect(dom["horizontalOverflow"] as? Bool == true && (dom["brokenImages"] as? [String])?.count == 3)
        let errors = try #require(audit.json["errors"] as? [String: Any])
        #expect(errors["consoleErrors"] as? Int == 1 && errors["consoleWarnings"] as? Int == 1)
        #expect(errors["failedRequests"] as? Int == 1)
        #expect(audit.json["resources"] == nil)
        #expect(get(h, "/active/audit").json["tabId"] as? String == tab.id.uuidString)

        #expect(h.store.replaceSurface(of: tab.id, with: HibernatedSurface(url: tab.url, title: "t")))
        let before = surface.evaluatedScripts.count
        let dormant = get(h, "/active/audit")
        #expect(dormant.status == 200 && dormant.json["jsAvailable"] as? Bool == false)
        #expect(dormant.json["vitals"] == nil && dormant.json["errors"] is [String: Any])
        #expect(surface.evaluatedScripts.count == before)

        #expect(get(h, "/tabs/\(UUID().uuidString)/audit").status == 404)
        #expect(get(makeHarness(), "/active/audit").status == 503)
    }

    @Test("GET storage：storage 摘要 + CDP cookie（無值）；非 http 頁面沒有 cookie；404")
    func storageEndpoint() throws {
        let h = makeHarness()
        let (tab, surface) = tab(h)
        surface.jsHandler = { script in
            guard script.contains("sessionStorage") else { return nil }
            return #"""
            {"localStorage":{"available":true,"count":2,"totalBytes":30,
               "items":[{"key":"token","bytes":20,"preview":"SECRET-TOKEN"},{"key":"theme","bytes":4,"preview":"dark"}]},
             "sessionStorage":{"available":false,"error":"SecurityError"}}
            """#
        }
        surface.devToolsHandler = { method, params in
            #expect(method == "Network.getCookies")
            #expect(params == #"{"urls":["https:\/\/app.example\/"]}"#)
            return #"{"cookies":[{"name":"sid","value":"COOKIE-SECRET","domain":"app.example","path":"/","size":17,"httpOnly":true,"secure":true,"session":true}]}"#
        }

        let path = "/tabs/\(tab.id.uuidString)/storage"
        let result = get(h, path)
        #expect(result.status == 200 && result.json["jsAvailable"] as? Bool == true)
        let local = try #require(result.json["localStorage"] as? [String: Any])
        let items = try #require(local["items"] as? [[String: Any]])
        #expect(items[0]["key"] as? String == "token" && items[0]["preview"] == nil && items[0]["redacted"] as? Bool == true)
        #expect(items[1]["preview"] as? String == "dark")
        #expect((result.json["sessionStorage"] as? [String: Any])?["error"] as? String == "SecurityError")
        let cookies = try #require(result.json["cookies"] as? [[String: Any]])
        #expect(cookies.count == 1 && cookies[0]["name"] as? String == "sid" && cookies[0]["value"] == nil)
        #expect(result.json["cookiesNote"] == nil)

        // 原始回應裡完全沒有秘密。
        let box = Box()
        h.server.route(BridgeRequest(method: "GET", path: path, queryItems: [:], headers: Self.auth, body: Data())) {
            box.response = $0
        }
        let raw = String(decoding: try #require(box.response).body, as: UTF8.self)
        #expect(!raw.contains("SECRET-TOKEN") && !raw.contains("COOKIE-SECRET"))

        // 引擎答不出 cookie：200 + note。
        surface.devToolsHandler = nil
        let noCookies = get(h, "/active/storage")
        #expect(noCookies.json["cookies"] == nil && noCookies.json["cookiesNote"] is String)

        let (blank, blankSurface) = self.tab(h, url: "about:blank")
        let calls = blankSurface.devToolsCalls.count
        let blankResult = get(h, "/tabs/\(blank.id.uuidString)/storage")
        #expect(blankResult.status == 200 && blankResult.json["cookies"] == nil)
        #expect(blankResult.json["cookiesNote"] as? String == "no cookies for non-http(s) pages")
        #expect(blankSurface.devToolsCalls.count == calls)

        #expect(get(h, "/tabs/\(UUID().uuidString)/storage").status == 404)
        #expect(get(makeHarness(), "/active/storage").status == 503)
    }
}
