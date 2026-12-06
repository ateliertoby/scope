import Foundation
import JavaScriptCore
import Testing

@testable import Browser
@testable import Shell

/// M4 M2：本機 Agent Bridge。
///
/// 安全閘的每一條規則都要在**不開 socket** 的情況下測到（`Browser/BridgeHTTP.swift`）；
/// 最後一組才真的開一個 loopback socket，證明 Shell 那一層有把規則接上。
@Suite("M4 M2 Agent Bridge")
struct AgentBridgeTests {

    // MARK: - 夾具

    static let token = String(repeating: "ab", count: 32)
    static let port: UInt16 = 19222

    private func request(method: String = "GET",
                         path: String = "/tabs",
                         headers: [String: String]? = nil) -> BridgeRequest {
        BridgeRequest(method: method, path: path, headers: headers ?? [
            "host": "127.0.0.1:19222",
            "authorization": "Bearer \(Self.token)",
        ])
    }

    private func raw(_ text: String) -> Data { Data(text.utf8) }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-bridge-tests-\(UUID().uuidString)")
        return url
    }

    // MARK: - Token

    @Test("token：64 個小寫十六進位字元，每次都不同")
    func tokenGeneration() throws {
        let hex = Set("0123456789abcdef")
        var seen: Set<String> = []
        for _ in 0..<50 {
            let token = try BridgeToken.generate()
            #expect(token.count == 64)
            #expect(token.allSatisfy { hex.contains($0) })
            seen.insert(token)
        }
        #expect(seen.count == 50)
    }

    @Test("token 檔：0600、父目錄 0700、覆寫是原子的、不留暫存檔")
    func tokenFileWrite() throws {
        let directory = tempDirectory().appendingPathComponent("nested/scope")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent().deletingLastPathComponent()) }
        let file = directory.appendingPathComponent("bridge-token")

        try BridgeToken.writeToken("first", to: file)
        try BridgeToken.writeToken(Self.token, to: file)

        let fm = FileManager.default
        let fileMode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        let dirMode = try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        #expect(fileMode?.intValue == 0o600)
        #expect(dirMode?.intValue == 0o700)
        #expect(BridgeToken.readToken(at: file) == Self.token)
        #expect(try fm.contentsOfDirectory(atPath: directory.path) == ["bridge-token"])
    }

    @Test("token 檔：umask 寬鬆時仍然是 0600")
    func tokenFileIgnoresUmask() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("bridge-token")
        let old = umask(0)
        defer { umask(old) }
        try BridgeToken.writeToken(Self.token, to: file)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test("token 路徑：預設 ~/.config/scope，可由環境變數覆寫")
    func tokenPath() {
        #expect(BridgeToken.defaultPath(environment: [:]).path.hasSuffix("/.config/scope/bridge-token"))
        #expect(BridgeToken.defaultPath(environment: ["SCOPE_BRIDGE_TOKEN_PATH": "/tmp/x/tok"]).path
                == "/tmp/x/tok")
    }

    @Test("常數時間比較")
    func constantTimeEquals() {
        #expect(BridgeToken.constantTimeEquals("abc", "abc"))
        #expect(BridgeToken.constantTimeEquals("", ""))
        #expect(!BridgeToken.constantTimeEquals("abc", "abd"))
        #expect(!BridgeToken.constantTimeEquals("abc", "abcd"))
        #expect(!BridgeToken.constantTimeEquals("abcd", "abc"))
        #expect(!BridgeToken.constantTimeEquals("", "a"))
        // 前綴相同但多一個 NUL：不能因為「補 0」而被當成相等。
        #expect(!BridgeToken.constantTimeEquals("abc", "abc\0"))
    }

    // MARK: - 設定

    @Test("設定：預設開在 19222；port 0、OFF、診斷模式停用；明確 port 優先")
    func config() {
        let normal = BridgeConfig.resolve(environment: [:], arguments: ["Scope"])
        #expect(normal.enabled && normal.port == 19222)

        #expect(!BridgeConfig.resolve(environment: ["SCOPE_BRIDGE_PORT": "0"], arguments: []).enabled)
        #expect(!BridgeConfig.resolve(environment: ["SCOPE_BRIDGE_PORT": "nope"], arguments: []).enabled)
        #expect(!BridgeConfig.resolve(environment: ["SCOPE_BRIDGE_OFF": "1"], arguments: []).enabled)
        #expect(!BridgeConfig.resolve(environment: ["SCOPE_TABS_TEST": "3"], arguments: []).enabled)
        #expect(!BridgeConfig.resolve(environment: ["SCOPE_DIAGNOSTIC": "1"], arguments: []).enabled)
        #expect(!BridgeConfig.resolve(environment: [:], arguments: ["Scope", "--dump-layout"]).enabled)
        // 與診斷無關的旋鈕不算診斷。
        #expect(BridgeConfig.resolve(environment: ["SCOPE_OBS_HZ": "2"], arguments: []).enabled)

        let explicit = BridgeConfig.resolve(environment: ["SCOPE_TABS_TEST": "3",
                                                          "SCOPE_BRIDGE_PORT": "40123"],
                                            arguments: [])
        #expect(explicit.enabled && explicit.port == 40123)
    }

    // MARK: - HTTP 解析

    @Test("解析：合法 GET、query、標頭小寫")
    func parseValidGet() {
        let data = raw("GET /active?max=10&q=a%20b HTTP/1.1\r\nHost: 127.0.0.1:19222\r\n"
                       + "Authorization: Bearer xyz\r\nX-Thing:  v  \r\n\r\n")
        guard case .complete(let request) = BridgeHTTPParser.parse(data) else {
            Issue.record("應該解析成功")
            return
        }
        #expect(request.method == "GET")
        #expect(request.path == "/active")
        #expect(request.queryItems == ["max": "10", "q": "a b"])
        #expect(request.headers["host"] == "127.0.0.1:19222")
        #expect(request.headers["authorization"] == "Bearer xyz")
        #expect(request.headers["x-thing"] == "v")
    }

    @Test("解析：標頭還沒收完 → incomplete")
    func parseIncomplete() {
        #expect(BridgeHTTPParser.parse(raw("GET /tabs HTTP/1.1\r\nHost: x\r\n")) == .incomplete)
        #expect(BridgeHTTPParser.parse(Data()) == .incomplete)
    }

    @Test("解析：不合法的請求 → 400")
    func parseMalformed() {
        let bad = [
            "GARBAGE\r\n\r\n",
            "GET /tabs\r\n\r\n",
            "GET tabs HTTP/1.1\r\n\r\n",                          // 不是 origin-form
            "GET http://evil.com/ HTTP/1.1\r\n\r\n",              // absolute-form
            "GET /tabs HTTP/2\r\n\r\n",
            "get /tabs HTTP/1.1\r\n\r\n",
            "GET /tabs HTTP/1.1\r\nNoColonHere\r\n\r\n",
            "GET /tabs HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",   // 重複 Host
        ]
        for text in bad {
            guard case .failure(let response) = BridgeHTTPParser.parse(raw(text)) else {
                Issue.record("應該拒絕：\(text.debugDescription)")
                continue
            }
            #expect(response.status == 400, "\(text.debugDescription)")
        }
    }

    @Test("解析：超過 16KB → 413（有沒有收完標頭都一樣）")
    func parseOversized() {
        let huge = "GET /tabs HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 17_000) + "\r\n\r\n"
        guard case .failure(let response) = BridgeHTTPParser.parse(raw(huge)) else {
            Issue.record("應該拒絕")
            return
        }
        #expect(response.status == 413)
        #expect(String(decoding: response.serialized(), as: UTF8.self)
            .hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))

        let noTerminator = Data(repeating: UInt8(ascii: "a"), count: BridgeHTTPParser.maxRequestSize + 1)
        guard case .failure(let r2) = BridgeHTTPParser.parse(noTerminator) else {
            Issue.record("應該拒絕")
            return
        }
        #expect(r2.status == 413)
    }

    // MARK: - 安全閘

    @Test("安全閘：合法請求放行（Host 四種寫法、大小寫不分）")
    func securityAllows() {
        for host in ["127.0.0.1:19222", "localhost:19222", "127.0.0.1", "localhost", "LOCALHOST:19222"] {
            let req = request(headers: ["host": host, "authorization": "Bearer \(Self.token)"])
            #expect(BridgeSecurity.validate(request: req, expectedToken: Self.token, port: Self.port) == nil,
                    "\(host)")
        }
        // scheme 不分大小寫。
        let lower = request(headers: ["host": "127.0.0.1:19222", "authorization": "bearer \(Self.token)"])
        #expect(BridgeSecurity.validate(request: lower, expectedToken: Self.token, port: Self.port) == nil)
    }

    @Test("安全閘：沒有／錯的 token → 401")
    func securityUnauthorized() {
        let cases: [[String: String]] = [
            ["host": "127.0.0.1:19222"],
            ["host": "127.0.0.1:19222", "authorization": ""],
            ["host": "127.0.0.1:19222", "authorization": "Bearer "],
            ["host": "127.0.0.1:19222", "authorization": "Bearer wrong"],
            ["host": "127.0.0.1:19222", "authorization": "Basic \(Self.token)"],
            ["host": "127.0.0.1:19222", "authorization": Self.token],
            ["host": "127.0.0.1:19222", "authorization": "Bearer \(Self.token)x"],
        ]
        for headers in cases {
            let response = BridgeSecurity.validate(request: request(headers: headers),
                                                   expectedToken: Self.token, port: Self.port)
            #expect(response?.status == 401, "\(headers)")
        }
        // 伺服器自己的 token 是空的（未初始化）：任何請求都不放行。
        let empty = BridgeSecurity.validate(request: request(headers: ["host": "127.0.0.1",
                                                                       "authorization": "Bearer x"]),
                                            expectedToken: "", port: Self.port)
        #expect(empty?.status == 401)
    }

    @Test("安全閘：Host 不對 → 403（DNS rebinding）")
    func securityBadHost() {
        for host in ["evil.com:19222", "evil.com", "127.0.0.1:80", "localhost:19223",
                     "127.0.0.1.evil.com:19222", "[::1]:19222", "0.0.0.0:19222", ""] {
            let response = BridgeSecurity.validate(
                request: request(headers: ["host": host, "authorization": "Bearer \(Self.token)"]),
                expectedToken: Self.token, port: Self.port)
            #expect(response?.status == 403, "\(host)")
        }
        let missing = BridgeSecurity.validate(
            request: request(headers: ["authorization": "Bearer \(Self.token)"]),
            expectedToken: Self.token, port: Self.port)
        #expect(missing?.status == 403)
    }

    @Test("安全閘：有 Origin → 403（就算 token 對）")
    func securityOrigin() {
        for origin in ["https://evil.com", "null", "http://127.0.0.1:19222"] {
            let response = BridgeSecurity.validate(
                request: request(headers: ["host": "127.0.0.1:19222",
                                           "authorization": "Bearer \(Self.token)",
                                           "origin": origin]),
                expectedToken: Self.token, port: Self.port)
            #expect(response?.status == 403, "\(origin)")
        }
    }

    @Test("安全閘：路由不允許的方法 → 405；未驗證的非 GET 先回 401")
    func securityMethod() {
        // M5 起 `POST /tabs` 是合法的，所以用一條只准 GET 的路徑。
        for method in ["POST", "PATCH", "PUT", "DELETE", "OPTIONS"] {
            let response = BridgeSecurity.validate(request: request(method: method, path: "/active"),
                                                   expectedToken: Self.token, port: Self.port)
            #expect(response?.status == 405, "\(method)")
        }
        let unauthenticated = BridgeSecurity.validate(
            request: request(method: "POST", headers: ["host": "127.0.0.1:19222"]),
            expectedToken: Self.token, port: Self.port)
        #expect(unauthenticated?.status == 401)
    }

    // MARK: - 回應

    @Test("回應：標頭齊全，沒有任何 CORS 標頭")
    func responseSerialization() throws {
        let response = BridgeHTTPResponse.json(body: BridgeHealth())
        let text = String(decoding: response.serialized(), as: UTF8.self)
        let parts = text.components(separatedBy: "\r\n\r\n")
        #expect(parts.count == 2)
        let head = parts[0]
        #expect(head.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(head.contains("Content-Type: application/json; charset=utf-8"))
        #expect(head.contains("Content-Length: \(response.body.count)"))
        #expect(head.contains("Cache-Control: no-store"))
        #expect(head.contains("Connection: close"))
        #expect(!head.lowercased().contains("access-control"))
        let body = try JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any]
        #expect(body?["ok"] as? Bool == true)
        #expect(body?["version"] as? String == "m5-m2")

        let png = BridgeHTTPResponse.png(data: Data([0x89, 0x50]))
        #expect(String(decoding: png.serialized(), as: UTF8.self).contains("Content-Type: image/png"))

        let error = BridgeHTTPResponse.error(status: 401, message: "unauthorized")
        let errorText = String(decoding: error.serialized(), as: UTF8.self)
        #expect(errorText.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        #expect(errorText.contains("\"error\":\"unauthorized\""))
    }

    @Test("路由")
    func routes() {
        #expect(BridgeRoute(path: "/health") == .health)
        #expect(BridgeRoute(path: "/tabs") == .tabs)
        #expect(BridgeRoute(path: "/tabs/") == .tabs)
        #expect(BridgeRoute(path: "/active") == .active)
        #expect(BridgeRoute(path: "/active/errors") == .activeErrors)
        #expect(BridgeRoute(path: "/active/screenshot") == .activeScreenshot)
        #expect(BridgeRoute(path: "/") == .notFound)
        #expect(BridgeRoute(path: "/eval") == .notFound)
    }

    // MARK: - Console 環

    @Test("console 環：每個分頁最多 50 條（保留最新的）、分頁之間互不影響、clear/remove")
    @MainActor
    func consoleRing() {
        let store = TabConsoleStore()
        let a = UUID()
        let b = UUID()
        for index in 0..<120 {
            store.append(ConsoleEntry(level: "error", message: "a\(index)", source: "s", line: index), for: a)
        }
        store.append(ConsoleEntry(level: "warning", message: "b0", source: "s", line: 1), for: b)

        let entries = store.entries(for: a)
        #expect(entries.count == TabConsoleStore.capacityPerTab)
        #expect(entries.first?.message == "a70")
        #expect(entries.last?.message == "a119")
        #expect(store.entries(for: b).map(\.message) == ["b0"])

        store.clear(for: a)
        #expect(store.entries(for: a).isEmpty)
        #expect(store.entries(for: b).count == 1)

        store.remove(tabID: b)
        #expect(store.entries(for: b).isEmpty)
        #expect(store.tabCount == 0)
    }

    @Test("console 訊息：超長訊息被截短")
    func consoleEntryCap() {
        let entry = ConsoleEntry(level: "error", message: String(repeating: "x", count: 100_000),
                                 source: "s", line: 1)
        #expect(entry.message.count == ConsoleEntry.maxMessageLength + 1)
    }

    // MARK: - 失敗請求

    private func event(tab: UUID?, url: String, status: Int, sequence: Int64) -> ResourceEvent {
        ResourceEvent(sequence: sequence, browserID: 1, rawType: 13, url: url,
                      firstParty: "https://example.com/", transferBytes: 10,
                      durationMS: 12, httpStatus: status, urlTruncated: false, tabID: tab)
    }

    @Test("失敗請求：收 4xx／5xx／0，略過 2xx／3xx 與未歸屬的")
    func failedRequests() {
        let tab = UUID()
        let other = UUID()
        var ledger = NetworkLedger()
        let statuses = [200, 204, 301, 304, 400, 404, 500, 503, 0]
        ledger.ingest(statuses.enumerated().map { index, status in
            event(tab: tab, url: "https://example.com/r\(status)?secret=1", status: status,
                  sequence: Int64(index))
        })
        ledger.ingest([event(tab: nil, url: "https://example.com/x", status: 500, sequence: 100),
                       event(tab: other, url: "https://example.com/o", status: 404, sequence: 101)])

        let failed = ledger.failedRequests(for: tab)
        #expect(failed.map(\.httpStatus) == [400, 404, 500, 503, 0])
        #expect(failed.first?.url == "https://example.com/r400")   // 已消毒，沒有 query
        #expect(failed.first?.type == "xhr")
        #expect(ledger.failedRequests(for: other).count == 1)

        ledger.clearFailedRequests(for: tab)
        #expect(ledger.failedRequests(for: tab).isEmpty)
        #expect(ledger.failedRequests(for: other).count == 1)
    }

    @Test("失敗請求：每個分頁最多 50 條")
    func failedRequestsCap() {
        let tab = UUID()
        var ledger = NetworkLedger()
        ledger.ingest((0..<80).map { event(tab: tab, url: "https://example.com/\($0)", status: 404,
                                           sequence: Int64($0)) })
        let failed = ledger.failedRequests(for: tab)
        #expect(failed.count == NetworkLedger.failedRequestsPerTab)
        #expect(failed.last?.url == "https://example.com/79")
        // 失敗請求不影響總量的自檢。
        #expect(ledger.report(titles: [:]).isConsistent)
    }

    // MARK: - 頁面語境

    @Test("頁面語境：解析合法 JSON")
    func parseContext() {
        let json = #"{"selection":"hi","scrollY":120,"scrollHeight":5000,"viewportHeight":800,"text":"body","truncated":false}"#
        let context = PageContextScript.parse(json)
        #expect(context == ExtractedPageContext(selection: "hi", scrollY: 120, scrollHeight: 5000,
                                                viewportHeight: 800, text: "body", truncated: false))
    }

    @Test("頁面語境：nil／空／壞掉／缺欄位 → nil")
    func parseContextInvalid() {
        #expect(PageContextScript.parse(nil) == nil)
        #expect(PageContextScript.parse("") == nil)
        #expect(PageContextScript.parse("   ") == nil)
        #expect(PageContextScript.parse("{not json") == nil)
        #expect(PageContextScript.parse("[1,2]") == nil)
        #expect(PageContextScript.parse("undefined") == nil)
        #expect(PageContextScript.parse(#"{"selection":"x"}"#) == nil)
    }

    @Test("頁面語境：Swift 這邊再夾一次上限，負數與非有限值歸零")
    func parseContextClamps() {
        let long = String(repeating: "t", count: PageContextScript.maxTextLength + 10)
        let json = #"{"selection":"","scrollY":-5,"scrollHeight":1e300,"viewportHeight":"x","text":"\#(long)","truncated":false}"#
        let context = PageContextScript.parse(json)
        #expect(context?.text.count == PageContextScript.maxTextLength)
        #expect(context?.truncated == true)
        #expect(context?.scrollY == 0)
        #expect(context?.viewportHeight == 0)
        #expect(context?.scrollHeight == Int(Int32.max))
    }

    /// 真的執行那段 JS（JavaScriptCore + 假的 window/document），再用 Swift 解析：
    /// 驗兩邊的欄位名與上限是同一份約定。
    private func runExtract(selection: String, text: String) -> String? {
        let context = JSContext()!
        context.setObject(selection, forKeyedSubscript: "__sel" as NSString)
        context.setObject(text, forKeyedSubscript: "__text" as NSString)
        context.evaluateScript("""
        var window = { scrollY: 120.6, innerHeight: 800.2,
                       getSelection: function () { return { toString: function () { return __sel; } }; } };
        var document = { documentElement: { scrollHeight: 5000.4 }, body: { innerText: __text } };
        """)
        return context.evaluateScript(PageContextScript.extractExpression)?.toString()
    }

    @Test("頁面語境：JS 在 JavaScriptCore 跑得通，輸出 Swift 解析得了")
    func extractScriptRuns() {
        let context = PageContextScript.parse(runExtract(selection: "  picked  ",
                                                         text: "\n a\n\n\n\n\nb \n"))
        #expect(context == ExtractedPageContext(selection: "picked", scrollY: 121, scrollHeight: 5000,
                                                viewportHeight: 800, text: "a\n\nb", truncated: false))
    }

    @Test("頁面語境：JS 自己截短正文與選取文字")
    func extractScriptTruncates() {
        let context = PageContextScript.parse(runExtract(
            selection: String(repeating: "s", count: 9_000),
            text: String(repeating: "t", count: 40_000)))
        #expect(context?.text.count == PageContextScript.maxTextLength)
        #expect(context?.selection.count == PageContextScript.maxSelectionLength)
        #expect(context?.truncated == true)
    }

    @Test("active 語境：讀不到頁面時只有中繼資料")
    func activeContextWithoutPage() {
        let tab = BridgeTabInfo(id: UUID(), index: 0, title: "T", url: "https://a.com/",
                                isActive: true, isLoading: false, isHibernated: true, scrollY: 300)
        let context = BridgeActiveContext(tab: tab, page: nil)
        #expect(context.jsAvailable == false)
        #expect(context.scrollY == 300)
        #expect(context.text.isEmpty && context.selection.isEmpty)
    }
}

// MARK: - 真的開 socket

/// 證明 `AgentBridgeServer` 有把安全閘接上：同一套規則，經過真的 TCP。
@Suite("M4 M2 Agent Bridge（loopback socket）", .serialized)
@MainActor
struct AgentBridgeServerTests {

    private func makeServer() -> (AgentBridgeServer, URL, UInt16) {
        let port = UInt16.random(in: 41_000...59_000)
        let tokenPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-bridge-server-\(UUID().uuidString)/bridge-token")
        let config = BridgeConfig.resolve(environment: ["SCOPE_BRIDGE_PORT": String(port),
                                                        "SCOPE_BRIDGE_TOKEN_PATH": tokenPath.path],
                                          arguments: [])
        return (AgentBridgeServer(config: config) { nil }, tokenPath, port)
    }

    private func waitReady(_ server: AgentBridgeServer) async {
        for _ in 0..<100 where !server.isReady {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func get(_ path: String, port: UInt16, headers: [String: String]) async throws
        -> (Int, [String: Any]?) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.timeoutInterval = 5
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let (data, response) = try await URLSession(configuration: configuration).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (status, try? JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("端到端：token、Host、Origin 都在 socket 上生效；停止時刪掉 token 檔")
    func endToEnd() async throws {
        let (server, tokenPath, port) = makeServer()
        defer { try? FileManager.default.removeItem(at: tokenPath.deletingLastPathComponent()) }
        server.start()
        await waitReady(server)
        try #require(server.isReady)

        let token = try #require(BridgeToken.readToken(at: tokenPath))
        #expect(token.count == 64)
        let mode = try FileManager.default.attributesOfItem(atPath: tokenPath.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        let auth = ["Authorization": "Bearer \(token)"]

        let (healthStatus, health) = try await get("/health", port: port, headers: auth)
        #expect(healthStatus == 200)
        #expect(health?["version"] as? String == "m5-m2")

        #expect(try await get("/health", port: port, headers: [:]).0 == 401)
        #expect(try await get("/health", port: port,
                              headers: ["Authorization": "Bearer nope"]).0 == 401)
        #expect(try await get("/health", port: port,
                              headers: auth.merging(["Origin": "https://evil.com"]) { $1 }).0 == 403)
        #expect(try await get("/nope", port: port, headers: auth).0 == 404)
        // 沒有視窗（provider 回 nil）：回 503，不 crash。
        #expect(try await get("/tabs", port: port, headers: auth).0 == 503)

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: tokenPath.path))
    }

    @Test("port 被佔：不寫 token、不 crash")
    func portBusy() async throws {
        let (first, tokenPath, port) = makeServer()
        defer { try? FileManager.default.removeItem(at: tokenPath.deletingLastPathComponent()) }
        first.start()
        await waitReady(first)
        try #require(first.isReady)
        let original = BridgeToken.readToken(at: tokenPath)

        let config = BridgeConfig.resolve(environment: ["SCOPE_BRIDGE_PORT": String(port),
                                                        "SCOPE_BRIDGE_TOKEN_PATH": tokenPath.path],
                                          arguments: [])
        let second = AgentBridgeServer(config: config) { nil }
        second.start()
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(!second.isReady)
        #expect(BridgeToken.readToken(at: tokenPath) == original)

        second.stop()
        #expect(BridgeToken.readToken(at: tokenPath) == original)
        first.stop()
    }
}
