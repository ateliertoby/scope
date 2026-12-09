import AppKit
import Content
import Foundation
import Testing

@testable import Browser
@testable import Shell

/// M7 M1：Agent 原生 DevTools —— 脫敏紅線、CDP 解析、每分頁環與 delta 游標、bridge 路由、工具列徽章。
///
/// 端到端的部分一律經 `AgentBridgeServer.route`（不開 socket），CDP 事件由 `FakeSurface.emitDevTools`
/// 送進 `AgentContextProvider.noteDevToolsEvent` —— 與 `BrowserWindowController` 的接線同一條路。
@Suite("M7 M1 DevTools")
@MainActor
struct DevToolsStoreTests {

    // MARK: - 夾具

    static let token = String(repeating: "ab", count: 32)
    static let auth = ["host": "127.0.0.1:19222", "authorization": "Bearer \(token)"]

    private final class Clock {
        var now: TimeInterval = 1_000
    }

    private func cdp(_ method: String, _ params: [String: Any]) -> CDPDevToolsEvent? {
        CDPMessageParser.parse(method: method,
                               paramsJSON: try! JSONSerialization.data(withJSONObject: params), now: 1_000)
    }

    private func exceptionParams(_ text: String = "TypeError: boom is not a function",
                                 url: String = "https://app.example/main.js", line: Int = 9,
                                 frames: Int = 2) -> [String: Any] {
        let callFrames: [[String: Any]] = (0..<frames).map { index in
            ["functionName": index == 0 ? "handleClick" : "", "url": url,
             "lineNumber": line + index, "columnNumber": 4]
        }
        return ["timestamp": 1_700_000_000_000.0,
                "exceptionDetails": [
                    "exceptionId": 1, "text": "Uncaught", "lineNumber": line, "columnNumber": 4, "url": url,
                    "exception": ["type": "object", "subtype": "error",
                                  "description": "\(text)\n    at handleClick (main.js:10:5)"],
                    "stackTrace": ["callFrames": callFrames],
                ] as [String: Any]]
    }

    private func consoleParams(_ type: String, _ args: [[String: Any]],
                               url: String = "https://app.example/app.js", line: Int = 2) -> [String: Any] {
        ["type": type, "args": args, "executionContextId": 1, "timestamp": 1.0,
         "stackTrace": ["callFrames": [["functionName": "load", "url": url, "lineNumber": line, "columnNumber": 0],
                                       ["functionName": "", "url": url, "lineNumber": 40, "columnNumber": 2]]]]
    }

    private func requestParams(_ id: String, url: String, type: String = "Fetch", method: String = "GET",
                               loader: String = "L1", timestamp: Double = 10,
                               headers: [String: String] = [:], postData: Bool = false) -> [String: Any] {
        ["requestId": id, "loaderId": loader, "timestamp": timestamp, "type": type, "wallTime": 1.0,
         "request": ["url": url, "method": method, "headers": headers, "hasPostData": postData] as [String: Any]]
    }

    private func responseParams(_ id: String, status: Int, mime: String = "application/json",
                                headers: [String: String] = [:]) -> [String: Any] {
        ["requestId": id, "timestamp": 10.1, "type": "Fetch",
         "response": ["url": "x", "status": status, "statusText": status >= 400 ? "Not Found" : "OK",
                      "mimeType": mime, "headers": headers] as [String: Any]]
    }

    // MARK: - 脫敏

    @Test("header：敏感欄位不分大小寫遮蔽，其他原樣；值過長截短")
    func headerRedaction() {
        let redacted = DevToolsRedaction.redactHeaders([
            "Authorization": "Bearer secret", "COOKIE": "a=b", "Set-Cookie": "sid=1", "x-api-key": "k",
            "X-CSRF-Token": "t", "x-xsrf-token": "t", "X-Session-Token": "t", "Proxy-Authorization": "p",
            "X-Auth-Token": "t", "Content-Type": "application/json", "Accept": "*/*",
            "X-Long": String(repeating: "a", count: 2_000),
        ])
        for name in ["Authorization", "COOKIE", "Set-Cookie", "x-api-key", "X-CSRF-Token", "x-xsrf-token",
                     "X-Session-Token", "Proxy-Authorization", "X-Auth-Token"] {
            #expect(redacted[name] == "[REDACTED]", "\(name)")
        }
        #expect(redacted["Content-Type"] == "application/json")
        #expect(redacted["Accept"] == "*/*")
        #expect(redacted["X-Long"]?.count == 1_001)
    }

    @Test("URL：敏感 query 遮蔽、普通參數保留；去掉 fragment 與帳密；data: 縮短")
    func urlRedaction() {
        let url = DevToolsRedaction.sanitizeURL(
            "https://user:pw@api.example/v1/items?page=2&filter=active&access_token=abc&API_KEY=k"
                + "&authCode=x&X-Amz-Signature=s&client_secret=c&author=me&design=flat&sig=1#frag")
        #expect(url.hasPrefix("https://api.example/v1/items?"))
        #expect(!url.contains("user") && !url.contains("pw@") && !url.contains("#frag"))
        for kept in ["page=2", "filter=active", "author=me", "design=flat"] {
            #expect(url.contains(kept), "\(kept)")
        }
        for hidden in ["access_token=[REDACTED]", "API_KEY=[REDACTED]", "authCode=[REDACTED]",
                       "X-Amz-Signature=[REDACTED]", "client_secret=[REDACTED]", "sig=[REDACTED]"] {
            #expect(url.contains(hidden), "\(hidden)")
        }
        for leaked in ["abc", "=k&", "=x&", "=s&", "=c&"] {
            #expect(!url.contains(leaked), "\(leaked)")
        }
        #expect(DevToolsRedaction.sanitizeURL("https://a.example/x?q=hello") == "https://a.example/x?q=hello")
        #expect(DevToolsRedaction.sanitizeURL("data:image/png;base64,AAAA") == "data:image/png,…")

        for key in ["token", "Password", "passwd", "pwd", "session_id", "jwt", "apikey", "refresh_token",
                    "credentials", "user[pwd]", "code", "key", "auth"] {
            #expect(DevToolsRedaction.isSensitiveKey(key), "\(key)")
        }
        for key in ["page", "author", "design", "monkey", "postcode", "q", "sort", "keyword"] {
            #expect(!DevToolsRedaction.isSensitiveKey(key), "\(key)")
        }
    }

    @Test("body：JSON 敏感字串欄位與表單值遮蔽，其他不動")
    func bodyRedaction() {
        let json = DevToolsRedaction.redactBody(#"{"user":"amy","password":"hunter2","nested":{"access_token":"t\"x"}}"#)
        #expect(json == #"{"user":"amy","password":"[REDACTED]","nested":{"access_token":"[REDACTED]"}}"#)
        #expect(DevToolsRedaction.redactBody("user=amy&password=hunter2") == "user=amy&password=[REDACTED]")
        #expect(DevToolsRedaction.redactBody("<html>token=1</html>") == "<html>token=1</html>")
    }

    @Test("body 截斷：16KB 以 UTF-8 bytes 計，不切開多位元組字元")
    func truncation() {
        #expect(DevToolsRedaction.truncateBody("short") == ("short", false))
        let ascii = DevToolsRedaction.truncateBody(String(repeating: "a", count: 20_000))
        #expect(ascii.truncated && ascii.text.utf8.count == 16_384)

        // 中文 3 bytes、emoji 4 bytes：16_384 不是它們的倍數。
        for unit in ["中", "😀", "é"] {
            let result = DevToolsRedaction.truncateBody(String(repeating: unit, count: 10_000))
            #expect(result.truncated)
            #expect(result.text.utf8.count <= 16_384)
            #expect(result.text.utf8.count > 16_384 - 4)
            #expect(result.text.allSatisfy { String($0) == unit })
        }
        let small = DevToolsRedaction.truncateBody("中文", maxBytes: 4)
        #expect(small == ("中", true))
    }

    // MARK: - CDP 解析

    @Test("Runtime.exceptionThrown：訊息與 OnConsoleMessage 同寫法、行列 1 起算、stack 最多 8 格")
    func parseException() throws {
        guard case .console(let entry) = try #require(cdp("Runtime.exceptionThrown", exceptionParams(frames: 12)))
        else { Issue.record("不是 console"); return }
        #expect(entry.level == "error" && entry.isException)
        #expect(entry.message == "Uncaught TypeError: boom is not a function")
        #expect(entry.source == "https://app.example/main.js")
        #expect(entry.line == 10 && entry.column == 5)
        #expect(entry.stack.count == 8)
        #expect(entry.stack[0] == "handleClick (https://app.example/main.js:10:5)")
        #expect(entry.stack[1] == "https://app.example/main.js:11:5")

        // 拋出的不是 Error 物件（`throw "x"`）。
        var params = exceptionParams()
        var details = params["exceptionDetails"] as! [String: Any]
        details["exception"] = ["type": "string", "value": "plain"]
        details["url"] = nil
        params["exceptionDetails"] = details
        guard case .console(let plain) = try #require(cdp("Runtime.exceptionThrown", params)) else { return }
        #expect(plain.message == "Uncaught plain")
        #expect(plain.source == "https://app.example/main.js" && plain.line == 10)
    }

    @Test("Runtime.consoleAPICalled：級別對應、參數格式、只有 warning／error／trace 帶 stack")
    func parseConsole() throws {
        let levels = ["error": "error", "assert": "error", "warning": "warning", "info": "info",
                      "debug": "debug", "trace": "debug", "log": "log", "dir": "log", "table": "log"]
        for (type, level) in levels {
            #expect(CDPMessageParser.consoleLevel(type) == level, "\(type)")
        }

        let args: [[String: Any]] = [
            ["type": "string", "value": "count"], ["type": "number", "value": 3, "description": "3"],
            ["type": "boolean", "value": true], ["type": "undefined"], ["type": "object", "subtype": "null"],
            ["type": "object", "description": "Object",
             "preview": ["type": "object", "overflow": false,
                         "properties": [["name": "a", "type": "number", "value": "1"],
                                        ["name": "b", "type": "string", "value": "x"]]]],
            ["type": "object", "subtype": "array", "description": "Array(2)",
             "preview": ["type": "object", "subtype": "array", "overflow": true,
                         "properties": [["name": "0", "type": "number", "value": "1"]]]],
        ]
        guard case .console(let log) = try #require(cdp("Runtime.consoleAPICalled", consoleParams("log", args)))
        else { return }
        #expect(log.message == #"count 3 true undefined null {a: 1, b: "x"} [1, …]"#)
        #expect(log.level == "log" && log.stack.isEmpty && !log.isException)
        #expect(log.source == "https://app.example/app.js" && log.line == 3 && log.column == 1)

        let warnArgs: [[String: Any]] = [["type": "string", "value": "deprecated"]]
        guard case .console(let warn) = try #require(cdp("Runtime.consoleAPICalled", consoleParams("warning", warnArgs)))
        else { return }
        #expect(warn.level == "warning" && warn.stack == ["load (https://app.example/app.js:3:1)",
                                                          "https://app.example/app.js:41:3"])

        guard case .console(let assertion) = try #require(
            cdp("Runtime.consoleAPICalled", consoleParams("assert", [["type": "string", "value": "x > 0"]])))
        else { return }
        #expect(assertion.level == "error" && assertion.message == "Assertion failed: x > 0")
    }

    @Test("Scope 自己的 SCOPE: 通道、空事件、壞 JSON、未知方法一律略過")
    func parseIgnores() {
        #expect(cdp("Runtime.consoleAPICalled", consoleParams("log", [["type": "string", "value": "SCOPE:0:120"]])) == nil)
        #expect(cdp("Runtime.consoleAPICalled", consoleParams("log", [["type": "string", "value": "SCOPE:PIN:{}"]])) == nil)
        #expect(cdp("Runtime.consoleAPICalled", consoleParams("clear", [])) == nil)
        #expect(cdp("Network.dataReceived", ["requestId": "1"]) == nil)
        #expect(cdp("Network.requestWillBeSent", requestParams("1", url: "data:text/plain,hi")) == nil)
        #expect(CDPMessageParser.parse(method: "Runtime.exceptionThrown", paramsJSON: Data("nope".utf8)) == nil)
        #expect(CDPMessageParser.parse(method: "Network.loadingFinished", paramsJSON: Data("{}".utf8)) == nil)
    }

    @Test("Network：請求帶脫敏的網址與 header；回應、完成、失敗")
    func parseNetwork() throws {
        let request = try #require(cdp("Network.requestWillBeSent", requestParams(
            "7.1", url: "https://api.example/login?next=/home&token=abc", method: "POST",
            headers: ["Authorization": "Bearer x", "Content-Type": "application/json"], postData: true)))
        guard case .requestWillBeSent(let sent) = request else { Issue.record("型別不對"); return }
        #expect(sent.requestID == "7.1" && sent.method == "POST" && sent.type == "fetch" && sent.hasPostData)
        #expect(sent.url == "https://api.example/login?next=/home&token=[REDACTED]")
        #expect(sent.headers == ["Authorization": "[REDACTED]", "Content-Type": "application/json"])

        guard case .responseReceived(let response) = try #require(
            cdp("Network.responseReceived", responseParams("7.1", status: 404, headers: ["Set-Cookie": "s=1"])))
        else { return }
        #expect(response.status == 404 && response.headers["Set-Cookie"] == "[REDACTED]")

        #expect(cdp("Network.loadingFinished", ["requestId": "7.1", "timestamp": 10.25, "encodedDataLength": 512])
                == .loadingFinished(requestID: "7.1", timestamp: 10.25, encodedBytes: 512))
        #expect(cdp("Network.loadingFailed", ["requestId": "7.1", "timestamp": 11.0, "type": "Fetch",
                                              "errorText": "net::ERR_CONNECTION_REFUSED", "canceled": false])
                == .loadingFailed(requestID: "7.1", timestamp: 11.0, errorText: "net::ERR_CONNECTION_REFUSED",
                                  canceled: false))
    }

    // MARK: - TabDevToolsStore

    private func record(_ store: TabDevToolsStore, _ tab: UUID, _ method: String, _ params: [String: Any]) {
        guard let event = cdp(method, params) else { Issue.record("\(method) 解析失敗"); return }
        store.recordCDPEvent(event, for: tab)
    }

    private func log(_ store: TabDevToolsStore, _ tab: UUID, _ type: String, _ text: String, line: Int = 2) {
        record(store, tab, "Runtime.consoleAPICalled",
               consoleParams(type, [["type": "string", "value": text]], line: line))
    }

    @Test("網路生命週期：404 與連線失敗算失敗、取消不算；耗時與大小；短 ID")
    func networkLifecycle() throws {
        let store = TabDevToolsStore()
        let tab = UUID()
        record(store, tab, "Network.requestWillBeSent", requestParams("1", url: "https://a.example/ok"))
        record(store, tab, "Network.responseReceived", responseParams("1", status: 200))
        record(store, tab, "Network.loadingFinished", ["requestId": "1", "timestamp": 10.5, "encodedDataLength": 2048])
        record(store, tab, "Network.requestWillBeSent", requestParams("2", url: "https://a.example/missing"))
        record(store, tab, "Network.responseReceived", responseParams("2", status: 404))
        record(store, tab, "Network.loadingFinished", ["requestId": "2", "timestamp": 10.2, "encodedDataLength": 10])
        record(store, tab, "Network.requestWillBeSent", requestParams("3", url: "https://down.example/api"))
        record(store, tab, "Network.loadingFailed", ["requestId": "3", "timestamp": 12.0,
                                                     "errorText": "net::ERR_CONNECTION_REFUSED"])
        record(store, tab, "Network.requestWillBeSent", requestParams("4", url: "https://a.example/aborted"))
        record(store, tab, "Network.loadingFailed", ["requestId": "4", "timestamp": 10.1,
                                                     "errorText": "net::ERR_ABORTED", "canceled": true])
        // 不認識的 requestId（例如已被擠出環）不會長出新條目。
        record(store, tab, "Network.loadingFailed", ["requestId": "zzz", "timestamp": 1, "errorText": "x"])

        let all = store.networkEntries(for: tab)
        #expect(all.map(\.id) == ["r1", "r2", "r3", "r4"])
        let ok = try #require(store.networkEntry(for: tab, id: "r1"))
        #expect(ok.status == 200 && !ok.failed && ok.encodedBytes == 2048 && abs(ok.durationMS - 500) < 0.001)
        #expect(ok.mimeType == "application/json" && ok.type == "fetch")
        #expect(store.networkEntry(for: tab, id: "r2")?.failed == true)
        let refused = try #require(store.networkEntry(for: tab, id: "r3"))
        #expect(refused.failed && refused.status == 0 && refused.errorText == "net::ERR_CONNECTION_REFUSED")
        let aborted = try #require(store.networkEntry(for: tab, id: "r4"))
        #expect(!aborted.failed && aborted.errorText == "net::ERR_ABORTED")
        #expect(store.networkEntries(for: tab, failedOnly: true).map(\.id) == ["r2", "r3"])
        #expect(store.networkEntries(for: tab, filter: "A.EXAMPLE").map(\.id) == ["r1", "r2", "r4"])
        #expect(store.networkEntries(for: tab, limit: 2).map(\.id) == ["r3", "r4"])
        #expect(store.networkEntry(for: tab, id: "r99") == nil)
        #expect(store.networkEntry(for: UUID(), id: "r1") == nil)
        #expect(store.errorCount(for: tab) == 2)
    }

    @Test("環：console 與 network 各 100 條；洗版的 log 先被擠掉，錯誤留下")
    func ringEviction() {
        let store = TabDevToolsStore()
        let tab = UUID()
        log(store, tab, "error", "first error")
        for index in 0..<150 { log(store, tab, "log", "noise \(index)") }
        let all = store.consoleEntries(for: tab, level: "all", limit: 100)
        #expect(all.count == 100)
        #expect(all.first?.message == "first error")
        #expect(all.last?.message == "noise 149")

        for index in 0..<120 { log(store, tab, "error", "e\(index)") }
        let errors = store.consoleEntries(for: tab, level: "all", limit: 100)
        #expect(errors.count == 100 && errors.allSatisfy(\.isError))
        #expect(errors.first?.message == "e20" && errors.last?.message == "e119")

        for index in 0..<130 {
            record(store, tab, "Network.requestWillBeSent", requestParams("\(index)", url: "https://a.example/\(index)"))
        }
        let network = store.networkEntries(for: tab, limit: 100)
        #expect(network.count == 100 && network.first?.id == "r31" && network.last?.id == "r130")
    }

    @Test("console 篩選：error／warn（預設）／all，limit 取最新的")
    func consoleFiltering() {
        let store = TabDevToolsStore()
        let tab = UUID()
        log(store, tab, "log", "a")
        log(store, tab, "warning", "b")
        log(store, tab, "error", "c")
        log(store, tab, "info", "d")
        log(store, tab, "debug", "e")
        #expect(store.consoleEntries(for: tab).map(\.message) == ["b", "c"])
        #expect(store.consoleEntries(for: tab, level: "error").map(\.message) == ["c"])
        #expect(store.consoleEntries(for: tab, level: "all").map(\.message) == ["a", "b", "c", "d", "e"])
        #expect(store.consoleEntries(for: tab, level: "all", limit: 2).map(\.message) == ["d", "e"])
        #expect(store.consoleEntries(for: UUID(), level: "all").isEmpty)
        #expect(store.errorCount(for: tab) == 1)
    }

    @Test("delta：游標之後的新 error 與新失敗；動作前開始、動作後失敗的請求也算；沒有就 nil")
    func deltaCursor() throws {
        let store = TabDevToolsStore()
        let tab = UUID()
        let other = UUID()
        log(store, tab, "error", "old")
        record(store, tab, "Network.requestWillBeSent", requestParams("slow", url: "https://a.example/slow"))

        let cursors = store.currentCursors(for: tab)
        #expect(store.deltaErrors(for: tab, sinceConsoleSeq: cursors.consoleSeq,
                                  sinceNetworkSeq: cursors.networkSeq) == nil)

        log(store, tab, "warning", "just a warning")
        log(store, tab, "log", "noise")
        log(store, other, "error", "other tab")
        #expect(store.deltaErrors(for: tab, sinceConsoleSeq: cursors.consoleSeq,
                                  sinceNetworkSeq: cursors.networkSeq) == nil)

        log(store, tab, "error", "new")
        record(store, tab, "Network.loadingFailed", ["requestId": "slow", "timestamp": 20, "errorText": "net::ERR_FAILED"])
        record(store, tab, "Network.requestWillBeSent", requestParams("ok", url: "https://a.example/ok"))
        record(store, tab, "Network.responseReceived", responseParams("ok", status: 200))

        let delta = try #require(store.deltaErrors(for: tab, sinceConsoleSeq: cursors.consoleSeq,
                                                   sinceNetworkSeq: cursors.networkSeq))
        #expect(delta.console.map(\.message) == ["new"])
        #expect(delta.network.map(\.url) == ["https://a.example/slow"])
        #expect(store.deltaErrors(for: UUID(), sinceConsoleSeq: 0, sinceNetworkSeq: 0) == nil)
    }

    @Test("導航清空：紀錄歸零、序號單調、短 ID 不重用；導航本身的 Document 請求保留；關分頁移除")
    func clearAndRemove() throws {
        let store = TabDevToolsStore()
        let tab = UUID()
        log(store, tab, "error", "old page")
        record(store, tab, "Network.requestWillBeSent", requestParams("a", url: "https://old.example/x", loader: "OLD"))
        record(store, tab, "Network.loadingFailed", ["requestId": "a", "timestamp": 11, "errorText": "x"])
        // 新頁面的主文件請求比 OnLoadStart 早到。
        record(store, tab, "Network.requestWillBeSent",
               requestParams("NEW", url: "https://new.example/", type: "Document", loader: "NEW"))
        record(store, tab, "Network.responseReceived", responseParams("NEW", status: 404))
        let before = store.currentCursors(for: tab)
        #expect(store.errorCount(for: tab) == 3)

        store.clear(for: tab)
        #expect(store.consoleEntries(for: tab, level: "all").isEmpty)
        #expect(store.networkEntries(for: tab).map(\.url) == ["https://new.example/"])
        #expect(store.errorCount(for: tab) == 1)
        #expect(store.currentCursors(for: tab) == before)

        log(store, tab, "error", "new page")
        #expect(store.currentCursors(for: tab).consoleSeq == before.consoleSeq + 1)
        record(store, tab, "Network.requestWillBeSent", requestParams("b", url: "https://new.example/app.js"))
        #expect(store.networkEntries(for: tab).last?.id == "r3")

        // 第二次清空：上一次之後沒有新的 Document 請求 → 全部清掉。
        store.clear(for: tab)
        #expect(store.networkEntries(for: tab).isEmpty)
        #expect(store.hasNetworkCapture(for: tab))

        store.remove(tabID: tab)
        #expect(store.tabCount == 0 && !store.hasNetworkCapture(for: tab))
    }

    @Test("去重：OnConsoleMessage 與 CDP 同一條只算一次（任一先到），保留帶 stack 的版本與原序號")
    func dedup() throws {
        let clock = Clock()
        let store = TabDevToolsStore(now: { clock.now })
        let tab = UUID()

        // 後備先到，CDP 後到 → 換成帶 stack 的版本。
        store.recordConsoleFallback(level: "error", message: "Uncaught TypeError: boom is not a function",
                                    source: "https://app.example/main.js", line: 10, for: tab)
        let seq = store.currentCursors(for: tab).consoleSeq
        record(store, tab, "Runtime.exceptionThrown", exceptionParams())
        var entries = store.consoleEntries(for: tab, level: "all")
        #expect(entries.count == 1)
        #expect(entries[0].isException && entries[0].stack.count == 2 && entries[0].seq == seq)
        #expect(store.currentCursors(for: tab).consoleSeq == seq)

        // CDP 先到，後備後到 → 後備被吃掉。訊息寫法不同但位置相同也算同一條。
        record(store, tab, "Runtime.consoleAPICalled",
               consoleParams("warning", [["type": "object", "description": "Object"]], line: 6))
        store.recordConsoleFallback(level: "warning", message: "[object Object]",
                                    source: "https://app.example/app.js", line: 7, for: tab)
        entries = store.consoleEntries(for: tab, level: "all")
        #expect(entries.count == 2)

        // 超過時限、或沒有 CDP（單元測試、CDP 未啟動）：後備照收。
        clock.now += 5
        store.recordConsoleFallback(level: "warning", message: "[object Object]",
                                    source: "https://app.example/app.js", line: 7, for: tab)
        store.recordConsoleFallback(level: "error", message: "only fallback", source: "", line: 0, for: tab)
        store.recordConsoleFallback(level: "error", message: "SCOPE:1:ignored", source: "", line: 0, for: tab)
        entries = store.consoleEntries(for: tab, level: "all")
        #expect(entries.map(\.message).suffix(2) == ["[object Object]", "only fallback"])
        #expect(entries.count == 4)
        #expect(store.errorCount(for: tab) == 2)
    }

    // MARK: - Bridge 路由與資料形狀

    @Test("路由：console／network／body；短 ID 嚴格；方法白名單")
    func routes() {
        let id = UUID()
        let base = "/tabs/\(id.uuidString)"
        #expect(BridgeRoute(path: "/active/console") == .activeConsole)
        #expect(BridgeRoute(path: "/active/network/") == .activeNetwork)
        #expect(BridgeRoute(path: base + "/console") == .tabConsole(id))
        #expect(BridgeRoute(path: base + "/network") == .tabNetwork(id))
        #expect(BridgeRoute(path: base + "/network/r12/body") == .tabNetworkBody(id, "r12"))
        #expect(BridgeRoute(path: base + "/network/r12/body").tabID == id)
        for bad in ["r0", "r", "x1", "r01", "r1a", "r12345678901", "..", "%2e"] {
            #expect(BridgeRoute(path: base + "/network/\(bad)/body") == .notFound, "\(bad)")
        }
        #expect(BridgeRoute(path: base + "/network/r1") == .notFound)
        #expect(BridgeRoute(path: "/tabs/nope/console") == .notFound)
        #expect(BridgeRoute(method: "POST", path: base + "/console") == .notFound)
        #expect(BridgeRoute.allowedMethods(for: base + "/network/r1/body") == "GET")
        #expect(DevToolsNetworkEntry.isValidID("r1") && DevToolsNetworkEntry.isValidID("r999999999"))
    }

    @Test("query：level 預設 warn、別名、壞值 400；limit 1…100；failed／filter")
    func queries() throws {
        #expect(try BridgeConsoleQuery.parse([:]) == BridgeConsoleQuery(level: "warn", limit: 50))
        #expect(try BridgeConsoleQuery.parse(["level": "ERROR", "limit": "5"]) == BridgeConsoleQuery(level: "error", limit: 5))
        #expect(try BridgeConsoleQuery.parse(["level": "warning"]).level == "warn")
        #expect(try BridgeConsoleQuery.parse(["level": "all", "limit": "100"]).limit == 100)
        for bad: [String: String] in [["level": "verbose"], ["limit": "0"], ["limit": "101"], ["limit": "-1"],
                                      ["limit": "abc"], ["limit": "+5"], ["limit": "1e2"]] {
            #expect(throws: BridgeBodyError.self) { try BridgeConsoleQuery.parse(bad) }
        }
        #expect(try BridgeNetworkQuery.parse([:]) == BridgeNetworkQuery(failedOnly: false, filter: nil, limit: 50))
        #expect(try BridgeNetworkQuery.parse(["failed": "1", "filter": "api", "limit": "3"])
                == BridgeNetworkQuery(failedOnly: true, filter: "api", limit: 3))
        #expect(try BridgeNetworkQuery.parse(["failed": "true"]).failedOnly)
        #expect(try BridgeNetworkQuery.parse(["failed": ""]).failedOnly)
        #expect(try !BridgeNetworkQuery.parse(["failed": "0", "filter": ""]).failedOnly)
        #expect(try BridgeNetworkQuery.parse(["filter": ""]).filter == nil)
        #expect(throws: BridgeBodyError.self) { try BridgeNetworkQuery.parse(["failed": "maybe"]) }
    }

    @Test("JSON 形狀：newErrors 與 stack 沒有時不出現（向後相容），有時完整")
    func encoding() throws {
        let tab = UUID()
        func object<T: Encodable>(_ value: T) throws -> [String: Any] {
            let response = BridgeHTTPResponse.json(body: value)
            return try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }
        let plain = try object(BridgeActResult(tabID: tab, action: "click", url: "https://a.example"))
        #expect(plain["newErrors"] == nil && plain["ok"] as? Bool == true)

        let entry = DevToolsConsoleEntry(seq: 3, level: "error", message: "boom", source: "s", line: 1,
                                         column: 2, stack: ["f (s:1:2)"], isException: true, timestamp: 5)
        let failed = DevToolsNetworkEntry(seq: 4, id: "r1", cdpRequestID: "9", method: "GET",
                                          url: "https://a.example/x", type: "xhr", status: 500, failed: true)
        let rich = try object(BridgeActResult(tabID: tab, action: "click", url: "u",
                                              newErrors: BridgeDeltaErrors(console: [entry], network: [failed])))
        let errors = try #require(rich["newErrors"] as? [String: Any])
        let console = try #require((errors["console"] as? [[String: Any]])?.first)
        #expect(console["stack"] as? [String] == ["f (s:1:2)"] && console["isException"] as? Bool == true)
        let network = try #require((errors["network"] as? [[String: Any]])?.first)
        #expect(network["id"] as? String == "r1" && network["status"] as? Int == 500)
        #expect(network["errorText"] == nil)

        let legacy = try object(ConsoleEntry(level: "error", message: "m", source: "s", line: 1))
        #expect(legacy["stack"] == nil)
        let withStack = try object(ConsoleEntry(level: "error", message: "m", source: "s", line: 1, stack: ["a"]))
        #expect(withStack["stack"] as? [String] == ["a"])
    }

    @Test("body 結果：脫敏、截斷、base64 原樣；壞結果 nil")
    func parseBodyResult() throws {
        let text = try #require(BridgeNetworkBodyPayload.parseBody(
            #"{"body":"{\"token\":\"abc\",\"ok\":true}","base64Encoded":false}"#, key: "body"))
        #expect(text.text == #"{"token":"[REDACTED]","ok":true}"# && !text.base64 && !text.truncated)
        let big = String(repeating: "x", count: 20_000)
        let binary = try #require(BridgeNetworkBodyPayload.parseBody(
            #"{"body":"\#(big)","base64Encoded":true}"#, key: "body"))
        #expect(binary.base64 && binary.truncated && binary.text.utf8.count == 16_384)
        #expect(BridgeNetworkBodyPayload.parseBody(nil, key: "body") == nil)
        #expect(BridgeNetworkBodyPayload.parseBody("{}", key: "body") == nil)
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
                                .appendingPathComponent("scope-devtools-\(UUID().uuidString)"))
        let provider = AgentContextProvider(store: store, scrolls: ScrollRegistry(), observation: { nil },
                                            window: { nil }, content: { nil })
        provider.actErrorSettleDelay = 0
        let config = BridgeConfig(enabled: false, port: 0, tokenPath: URL(fileURLWithPath: "/dev/null"),
                                  disabledReason: "test")
        return Harness(store: store, provider: provider, server: AgentBridgeServer(config: config) { provider })
    }

    /// 開一個分頁並接上 CDP 事件（與 `BrowserWindowController` 的 `decorate` 同一條路）。
    private func wiredTab(_ h: Harness, control: TabControl = .manual,
                          url: String = "https://app.example/") -> (TabModel, FakeSurface) {
        let tab = h.store.newTab(url: URL(string: url)!, select: control == .manual,
                                 origin: control == .manual ? .user : .agent, control: control)
        let surface = tab.surface as! FakeSurface
        surface.onDevToolsEvent = { [weak surface] method, params in
            guard let surface else { return }
            h.provider.noteDevToolsEvent(surface, method: method, params: params)
        }
        return (tab, surface)
    }

    private final class Box { var response: BridgeHTTPResponse? }

    private func send(_ h: Harness, _ method: String, _ path: String, query: [String: String] = [:],
                      body: String = "") -> Box {
        let box = Box()
        h.server.route(BridgeRequest(method: method, path: path, queryItems: query, headers: Self.auth,
                                     body: Data(body.utf8))) { box.response = $0 }
        return box
    }

    private func get(_ h: Harness, _ path: String,
                     query: [String: String] = [:]) -> (status: Int, json: [String: Any]) {
        call(h, "GET", path, query: query)
    }

    private func call(_ h: Harness, _ method: String, _ path: String,
                      query: [String: String] = [:], body: String = "") -> (status: Int, json: [String: Any]) {
        guard let response = send(h, method, path, query: query, body: body).response else {
            Issue.record("\(method) \(path) 沒有同步回應")
            return (-1, [:])
        }
        return (response.status,
                (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:])
    }

    @Test("GET console／network：目前分頁與指定分頁、篩選、404／400")
    func consoleAndNetworkEndpoints() throws {
        let h = makeHarness()
        let (tab, surface) = wiredTab(h)
        surface.emitDevTools("Runtime.exceptionThrown", exceptionParams())
        surface.emitDevTools("Runtime.consoleAPICalled", consoleParams("log", [["type": "string", "value": "hello"]]))
        surface.emitDevTools("Network.requestWillBeSent", requestParams("1", url: "https://api.example/a?token=x"))
        surface.emitDevTools("Network.responseReceived", responseParams("1", status: 500))
        surface.emitDevTools("Network.requestWillBeSent", requestParams("2", url: "https://cdn.example/b.js"))

        let path = "/tabs/\(tab.id.uuidString)"
        let console = get(h, path + "/console")
        #expect(console.status == 200 && console.json["level"] as? String == "warn")
        let entries = try #require(console.json["entries"] as? [[String: Any]])
        #expect(entries.count == 1 && (entries[0]["stack"] as? [String])?.count == 2)
        #expect((get(h, "/active/console", query: ["level": "all"]).json["entries"] as? [Any])?.count == 2)

        let network = get(h, path + "/network", query: ["failed": "1"])
        let failed = try #require(network.json["entries"] as? [[String: Any]])
        #expect(failed.count == 1 && failed[0]["url"] as? String == "https://api.example/a?token=[REDACTED]")
        #expect((get(h, "/active/network", query: ["filter": "cdn"]).json["entries"] as? [Any])?.count == 1)

        #expect(get(h, path + "/console", query: ["level": "nope"]).status == 400)
        #expect(get(h, path + "/network", query: ["limit": "500"]).status == 400)
        #expect(get(h, "/tabs/\(UUID().uuidString)/console").status == 404)
        #expect(get(h, "/tabs/\(UUID().uuidString)/network").status == 404)
    }

    @Test("GET network/:reqId/body：CDP 取 body（含 POST body）、脫敏、截斷；找不到 404")
    func networkBodyEndpoint() throws {
        let h = makeHarness()
        let (tab, surface) = wiredTab(h)
        surface.emitDevTools("Network.requestWillBeSent", requestParams(
            "77.3", url: "https://api.example/login", method: "POST",
            headers: ["Cookie": "sid=1", "Accept": "application/json"], postData: true))
        surface.emitDevTools("Network.responseReceived", responseParams("77.3", status: 401))
        surface.devToolsHandler = { method, params in
            #expect(params == #"{"requestId":"77.3"}"#)
            switch method {
            case "Network.getResponseBody":
                return #"{"body":"{\"error\":\"bad\",\"session\":\"s3cr3t\"}","base64Encoded":false}"#
            case "Network.getRequestPostData":
                return #"{"postData":"user=amy&password=hunter2"}"#
            default:
                return nil
            }
        }

        let result = get(h, "/tabs/\(tab.id.uuidString)/network/r1/body")
        #expect(result.status == 200)
        #expect(result.json["id"] as? String == "r1" && result.json["status"] as? Int == 401)
        #expect(result.json["responseBody"] as? String == #"{"error":"bad","session":"[REDACTED]"}"#)
        #expect(result.json["requestBody"] as? String == "user=amy&password=[REDACTED]")
        #expect((result.json["requestHeaders"] as? [String: String])?["Cookie"] == "[REDACTED]")
        #expect(result.json["truncated"] as? Bool == false && result.json["note"] == nil)
        #expect(surface.devToolsCalls.map(\.method) == ["Network.getResponseBody", "Network.getRequestPostData"])

        // 引擎答不出來：200 + note，不是錯誤。
        surface.devToolsHandler = nil
        let missing = get(h, "/tabs/\(tab.id.uuidString)/network/r1/body")
        #expect(missing.status == 200 && missing.json["responseBody"] == nil && missing.json["note"] is String)

        #expect(get(h, "/tabs/\(tab.id.uuidString)/network/r2/body").status == 404)
        #expect(get(h, "/tabs/\(UUID().uuidString)/network/r1/body").status == 404)
    }

    @Test("errors：有 CDP 時 console 帶 stack、失敗請求取自 CDP；沒有 CDP 時退回 M4 來源")
    func errorsEndpoint() throws {
        let h = makeHarness()
        let (tab, surface) = wiredTab(h)
        // 只有 OnConsoleMessage（沒有 CDP）：與 M4 相同，沒有 stack。
        h.provider.noteConsole(surface, level: "error", message: "legacy", source: "s.js", line: 3)
        var payload = get(h, "/active/errors").json
        var console = try #require(payload["console"] as? [[String: Any]])
        #expect(console.count == 1 && console[0]["stack"] == nil)

        surface.emitDevTools("Runtime.exceptionThrown", exceptionParams())
        surface.emitDevTools("Network.requestWillBeSent", requestParams("1", url: "https://api.example/x"))
        surface.emitDevTools("Network.loadingFailed", ["requestId": "1", "timestamp": 11, "errorText": "net::ERR_FAILED"])
        payload = get(h, "/tabs/\(tab.id.uuidString)/errors").json
        console = try #require(payload["console"] as? [[String: Any]])
        #expect(console.count == 2 && (console[1]["stack"] as? [String])?.first?.hasPrefix("handleClick") == true)
        let network = try #require(payload["network"] as? [[String: Any]])
        #expect(network.count == 1 && network[0]["httpStatus"] as? Int == 0)
    }

    @Test("act：動作期間的新錯誤附在 newErrors；之前的錯誤不算；沒有新錯誤時欄位不出現")
    func actNewErrors() throws {
        let h = makeHarness()
        _ = h.store.newTab(url: URL(string: "https://human.example")!)
        let (tab, surface) = wiredTab(h, control: .autopilot)
        surface.emitDevTools("Runtime.exceptionThrown", exceptionParams("Error: before"))
        let path = "/tabs/\(tab.id.uuidString)/act"

        let quiet = call(h, "POST", path, body: #"{"action":"reload"}"#)
        #expect(quiet.status == 200 && quiet.json["newErrors"] == nil)

        // 點擊：定位 JS 回來之前，頁面冒出一個錯誤與一個失敗請求。
        surface.deferJS = true
        let box = send(h, "POST", path, body: #"{"action":"click","ref":"@e1"}"#)
        surface.emitDevTools("Runtime.exceptionThrown", exceptionParams("Error: during"))
        surface.emitDevTools("Network.requestWillBeSent", requestParams("9", url: "https://api.example/save"))
        surface.emitDevTools("Network.responseReceived", responseParams("9", status: 500))
        surface.resolveNextJS(#"{"ok":true,"x":10,"y":20,"width":5,"height":5,"tag":"button","disabled":false}"#)
        let response = try #require(box.response)
        let json = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let errors = try #require(json["newErrors"] as? [String: Any])
        let console = try #require(errors["console"] as? [[String: Any]])
        #expect(console.map { $0["message"] as? String } == ["Uncaught Error: during"])
        #expect((errors["network"] as? [[String: Any]])?.first?["status"] as? Int == 500)
    }

    @Test("act settle：click 等 settle 才回、期間的錯誤算進去；wait／scroll 不額外等")
    func actSettle() async throws {
        let h = makeHarness()
        h.provider.actErrorSettleDelay = 0.05
        _ = h.store.newTab(url: URL(string: "https://human.example")!)
        let (tab, surface) = wiredTab(h, control: .autopilot)
        let path = "/tabs/\(tab.id.uuidString)/act"

        #expect(send(h, "POST", path, body: #"{"action":"scroll","dy":100}"#).response?.status == 200)

        let box = send(h, "POST", path, body: #"{"action":"press","key":"Enter"}"#)
        #expect(box.response == nil)
        surface.emitDevTools("Runtime.exceptionThrown", exceptionParams("Error: late"))
        try await Task.sleep(for: .milliseconds(300))
        let response = try #require(box.response)
        let json = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(((json["newErrors"] as? [String: Any])?["console"] as? [Any])?.count == 1)

        // 分頁在 settle 期間被關掉：仍然只回一次、動作本身成功。
        let closing = send(h, "POST", path, body: #"{"action":"reload"}"#)
        h.store.close(tab.id)
        h.provider.tabClosed(tab.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(closing.response?.status == 200)
    }

    @Test("錯誤數通知：新錯誤、導航清空時通知；log 不通知")
    func errorCountNotifications() {
        let h = makeHarness()
        let (tab, surface) = wiredTab(h)
        var notified: [UUID] = []
        h.provider.onErrorCountChanged = { notified.append($0) }

        surface.emitDevTools("Runtime.consoleAPICalled", consoleParams("log", [["type": "string", "value": "x"]]))
        #expect(notified.isEmpty)
        surface.emitDevTools("Runtime.exceptionThrown", exceptionParams())
        h.provider.noteConsole(surface, level: "error", message: "Uncaught TypeError: boom is not a function",
                               source: "https://app.example/main.js", line: 10)
        #expect(notified == [tab.id])
        #expect(h.provider.devTools.errorCount(for: tab.id) == 1)

        h.provider.navigationStarted(tab.id)
        #expect(notified == [tab.id, tab.id])
        #expect(h.provider.devTools.errorCount(for: tab.id) == 0)
        h.provider.navigationStarted(tab.id)
        #expect(notified.count == 2)
    }

    // MARK: - 工具列徽章

    @Test("錯誤徽章：0 時隱藏不佔位、有錯時 ⚠ N（>99 = 99+）、點擊開 DevTools")
    func errorPill() {
        #expect(NavigationToolbarView.errorPillLabel(1) == "1")
        #expect(NavigationToolbarView.errorPillLabel(99) == "99")
        #expect(NavigationToolbarView.errorPillLabel(100) == "99+")

        let toolbar = NavigationToolbarView(omnibox: OmniboxView())
        toolbar.frame = NSRect(x: 0, y: 0, width: 900, height: NavigationToolbarView.height)
        toolbar.layout()
        let omniboxWidth = toolbar.omnibox.frame.width
        #expect(toolbar.debugErrorPillState.isHidden)

        toolbar.update(canGoBack: false, canGoForward: false, isLoading: false, isPinModeActive: false,
                       isObservationVisible: false, errorCount: 2)
        toolbar.layout()
        let state = toolbar.debugErrorPillState
        #expect(!state.isHidden && state.label == "2" && state.width > 0)
        #expect(state.toolTip == "頁面有 2 個錯誤 — 點擊打開 DevTools（⌥⌘I）")
        #expect(toolbar.omnibox.frame.width < omniboxWidth)

        toolbar.setErrorCount(250)
        #expect(toolbar.debugErrorPillState.label == "99+")

        var opened = 0
        toolbar.onOpenDevTools = { opened += 1 }
        toolbar.debugClickErrorPill()
        #expect(opened == 1)

        // 手機寬度的視窗：徽章顯示時所有控制項仍在工具列內、互不重疊。
        toolbar.setFrameSize(NSSize(width: 375, height: NavigationToolbarView.height))
        toolbar.layout()
        let controls = toolbar.subviews.filter { ($0 is NSButton || $0 is OmniboxView) && !$0.isHidden }
        for (i, a) in controls.enumerated() {
            #expect(toolbar.bounds.contains(a.frame))
            for b in controls.dropFirst(i + 1) {
                #expect(!a.frame.intersects(b.frame), "\(a.frame) 與 \(b.frame) 重疊")
            }
        }
        toolbar.setFrameSize(NSSize(width: 900, height: NavigationToolbarView.height))

        toolbar.setErrorCount(0)
        toolbar.layout()
        #expect(toolbar.debugErrorPillState.isHidden)
        #expect(toolbar.omnibox.frame.width == omniboxWidth)
    }
}
