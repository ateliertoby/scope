import AppKit
import Foundation
import Testing

@testable import Browser
@testable import Shell

@Suite("Relaunch guard")
struct RelaunchGuardTests {

    private func status(active: Bool = false, idle: Double = .infinity,
                        dialog: Bool = false, download: Bool = false) -> RelaunchStatus {
        RelaunchStatus(isAppActive: active, secondsSinceLastUserInteraction: idle,
                       hasOpenJSDialog: dialog, hasActiveDownload: download)
    }

    @Test("閒置才放行；每一種忙碌各有原因")
    func decisions() {
        #expect(RelaunchGuard.evaluate(status()) == .allow)
        #expect(RelaunchGuard.evaluate(status(idle: 20)) == .allow)
        #expect(RelaunchGuard.evaluate(status(dialog: true)) == .busy(reason: "JS dialog is open"))
        #expect(RelaunchGuard.evaluate(status(download: true)) == .busy(reason: "download in progress"))
        #expect(RelaunchGuard.evaluate(status(active: true)) == .busy(reason: "Scope is currently active"))
        #expect(RelaunchGuard.evaluate(status(idle: 3.4))
            == .busy(reason: "user interacted recently (3s ago; idle threshold 20s)"))
    }

    @Test("次序：對話盒 → 下載 → 前景 → 最近活動")
    func priority() {
        #expect(RelaunchGuard.evaluate(status(active: true, idle: 0, dialog: true, download: true))
            == .busy(reason: "JS dialog is open"))
        #expect(RelaunchGuard.evaluate(status(active: true, idle: 0, download: true))
            == .busy(reason: "download in progress"))
        #expect(RelaunchGuard.evaluate(status(active: true, idle: 0))
            == .busy(reason: "Scope is currently active"))
    }

    @Test("門檻可調，負數當 0；NaN 與 infinity 不 crash，而且偏向不重啟")
    func thresholds() {
        #expect(RelaunchGuard.evaluate(status(idle: 5), idleThreshold: 5) == .allow)
        #expect(RelaunchGuard.evaluate(status(idle: 0), idleThreshold: -1) == .allow)
        #expect(RelaunchGuard.evaluate(status(idle: .nan)) != .allow)
        #expect(RelaunchGuard.evaluate(status(idle: 5), idleThreshold: .infinity) != .allow)
    }

    @Test("force 一律放行")
    func force() {
        #expect(RelaunchGuard.evaluate(status(active: true, idle: 0, dialog: true, download: true),
                                       force: true) == .allow)
    }
}

@Suite("Window session store")
struct WindowSessionStoreTests {

    private func withStore(_ body: (WindowSessionStore) throws -> Void) rethrows {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-windows-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // 目錄還不存在：`save` 要自己建。
        try body(WindowSessionStore(url: directory.appendingPathComponent("Default/windows.json")))
    }

    private static let snapshot = WindowSessionSnapshot(
        primaryFrame: WindowFrameSnapshot(x: 10, y: 20, width: 1180, height: 760),
        secondaryWindows: [
            SecondaryWindowSnapshot(
                frame: WindowFrameSnapshot(x: -900, y: 40.5, width: 800, height: 600),
                tabs: [WindowTabSnapshot(url: "https://a.example/", title: "甲", scrollY: 0, isActive: false),
                       WindowTabSnapshot(url: "https://b.example/x?y=1", title: "B", scrollY: 1234.5,
                                         isActive: true)]),
            SecondaryWindowSnapshot(
                frame: WindowFrameSnapshot(x: 0, y: 0, width: 500, height: 500),
                tabs: [WindowTabSnapshot(url: "http://localhost:5173/", title: "", scrollY: 8, isActive: true)]),
        ])

    @Test("預設位置在 session.db 旁邊")
    func location() {
        let url = WindowSessionStore().url
        #expect(url.lastPathComponent == "windows.json")
        #expect(url.deletingLastPathComponent().path
            == SessionStore.defaultURL().deletingLastPathComponent().path)
    }

    @Test("寫入再讀回一模一樣；再寫會整份取代")
    func roundTrip() throws {
        try withStore { store in
            try store.save(Self.snapshot)
            #expect(store.load() == Self.snapshot)
            #expect(store.load()?.version == 1)
            try store.save(WindowSessionSnapshot())
            #expect(store.load() == WindowSessionSnapshot())
        }
    }

    @Test("沒有檔案、壞 JSON、較新的版本 → nil")
    func unreadable() throws {
        try withStore { store in
            #expect(store.load() == nil)
            try store.save(WindowSessionSnapshot(version: 99))
            #expect(store.load() == nil)
            for text in ["", "{", "[]", #"{"version":1}"#] {
                try Data(text.utf8).write(to: store.url)
                #expect(store.load() == nil, "\(text)")
            }
        }
    }

    @Test("恢復計劃：只有 active 載入；丟掉開不回來的網址")
    func restorePlan() {
        let plan = Self.snapshot.secondaryWindows[0].restorePlan
        #expect(plan.map(\.isActive) == [false, true])
        #expect(plan.map(\.isHibernated) == [true, false])
        #expect(plan.map(\.scrollY) == [0, 1234.5])

        let frame = WindowFrameSnapshot(x: 0, y: 0, width: 1, height: 1)
        let hostile = SecondaryWindowSnapshot(frame: frame, tabs: [
            WindowTabSnapshot(url: "javascript:alert(1)", title: "", scrollY: 0, isActive: true),
            WindowTabSnapshot(url: "", title: "", scrollY: 0, isActive: false),
        ])
        #expect(hostile.restorePlan.isEmpty)
    }

    @Test("frame 夾進螢幕：原樣保留、拉回來、拔掉的螢幕、壞值")
    func clamping() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let side = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        func clamp(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ screens: [CGRect]) -> CGRect? {
            WindowFrameSnapshot(x: x, y: y, width: w, height: h).clamped(to: screens)
        }
        #expect(clamp(100, 50, 800, 600, [main, side]) == CGRect(x: 100, y: 50, width: 800, height: 600))
        #expect(clamp(1500, 50, 800, 600, [main, side]) == CGRect(x: 1500, y: 50, width: 800, height: 600))
        // 外接螢幕拔掉了。
        #expect(clamp(1500, 50, 800, 600, [main]) == CGRect(x: 640, y: 50, width: 800, height: 600))
        // 比螢幕大。
        #expect(clamp(-50, -50, 5000, 5000, [main]) == main)
        #expect(clamp(0, 0, 0, 600, [main]) == nil)
        #expect(clamp(.nan, 0, 800, 600, [main]) == nil)
        #expect(clamp(0, 0, 800, 600, []) == nil)
    }
}

@Suite("Relaunch：視窗與 bridge")
@MainActor
struct RelaunchShellTests {

    // MARK: - WindowManager

    @Test("secondary 視窗：恢復分頁（只有 active 有引擎）、frame，再存出來是同一份")
    func windowRoundTrip() throws {
        let manager = WindowManager()
        let saved = SecondaryWindowSnapshot(
            frame: WindowFrameSnapshot(x: 60, y: 70, width: 900, height: 640),
            // active 那一個會真的載入，標題由 `StubSurface` 換成 host。
            tabs: [WindowTabSnapshot(url: "https://a.example/", title: "A", scrollY: 300, isActive: false),
                   WindowTabSnapshot(url: "https://b.example/", title: "b.example", scrollY: 1200, isActive: true),
                   WindowTabSnapshot(url: "https://c.example/", title: "C", scrollY: 0, isActive: false)])
        let controller = try #require(manager.makeRestoredWindow(
            saved, visibleFrames: [CGRect(x: 0, y: 0, width: 1440, height: 875)]))

        #expect(!controller.debugIsSessionOwner)
        #expect(controller.debugActiveIndex == 1)
        #expect(controller.debugTabs.map(\.isDormant) == [true, false, true])
        #expect(controller.window?.frame == CGRect(x: 60, y: 70, width: 900, height: 640))

        // 視窗從未顯示（`isVisible == false`）也要存到：縮到 Dock 或隱藏時就是這個樣子。
        let snapshot = manager.windowSessionSnapshot()
        #expect(snapshot.primaryFrame == nil)
        #expect(snapshot.secondaryWindows == [saved])

        // 關掉的視窗不再存。
        controller.window?.close()
        #expect(manager.windowSessionSnapshot().secondaryWindows.isEmpty)
    }

    @Test("沒有恢復得回來的分頁：不開空視窗")
    func emptyWindow() {
        let snapshot = SecondaryWindowSnapshot(
            frame: WindowFrameSnapshot(x: 0, y: 0, width: 800, height: 600), tabs: [])
        #expect(WindowManager().makeRestoredWindow(snapshot, visibleFrames: []) == nil)
    }

    @Test("使用者活動：從未碰過是 infinity，碰過之後由 0 開始數")
    func interaction() {
        let manager = WindowManager()
        #expect(manager.relaunchStatus().secondsSinceLastUserInteraction == .infinity)
        manager.noteUserInteraction()
        #expect(manager.relaunchStatus().secondsSinceLastUserInteraction < 5)
        guard case .failure(let error) = manager.requestRelaunch(BridgeRelaunchRequest()) else {
            Issue.record("剛碰過就不應該放行")
            return
        }
        #expect(error.status == 409)
    }

    @Test("不是 .app（swift run、測試）→ 503，不會退出")
    func notABundle() {
        let expected = BridgeActionError(status: 503, message: "not running from a .app bundle")
        for path in ["/usr/bin", "/nonexistent/Scope.app"] {
            #expect(WindowManager().performRelaunch(activate: false, appPath: path) == .failure(expected))
        }
    }

    @Test("重啟指令：pid 與路徑只以位置參數傳遞")
    func relaunchCommand() throws {
        let path = "/tmp/a b\"$(touch x)'/Scope.app"
        let background = WindowManager.relaunchArguments(pid: 42, appPath: path, activate: false)
        #expect(background[0] == "-c")
        #expect(!background[1].contains("Scope.app"))
        #expect(!background[1].contains("42"))
        #expect(background[1].hasSuffix("exec /usr/bin/open -g -n \"$2\" --args --background"))
        #expect(Array(background[3...]) == ["42", path])
        #expect(WindowManager.relaunchArguments(pid: 42, appPath: path, activate: true)[1]
            .hasSuffix("exec /usr/bin/open -n \"$2\""))

        // 真的交給 sh 跑一次（`open` 換成 `printf`）：路徑要原樣到達。
        // pid 用一個已經結束的進程，所以不用等。
        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try dead.run()
        dead.waitUntilExit()
        var arguments = WindowManager.relaunchArguments(pid: dead.processIdentifier, appPath: path,
                                                        activate: false)
        arguments[1] = arguments[1].replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/printf '%s|'")
        let shell = Process()
        let pipe = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = arguments
        shell.standardOutput = pipe
        try shell.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        #expect(String(decoding: output, as: UTF8.self) == "-g|-n|\(path)|--args|--background|")
    }

    // MARK: - Bridge

    private final class Log {
        var requests: [BridgeRelaunchRequest] = []
    }

    /// provider 永遠回 nil：這些端點一個視窗都沒有也要能用。
    private func makeServer(_ result: Result<BridgeRelaunchPayload, BridgeActionError>? = nil)
        -> (AgentBridgeServer, Log) {
        let log = Log()
        let server = AgentBridgeServer(config: BridgeConfig(
            enabled: false, port: 0, tokenPath: URL(fileURLWithPath: "/dev/null"),
            disabledReason: "test")) { nil }
        if let result {
            server.relaunchApp = { request in
                log.requests.append(request)
                return result
            }
        }
        return (server, log)
    }

    private func call(_ server: AgentBridgeServer, _ method: String, _ path: String,
                      _ body: String = "") throws -> BridgeHTTPResponse {
        var response: BridgeHTTPResponse?
        server.route(BridgeRequest(method: method, path: path, body: Data(body.utf8))) { response = $0 }
        return try #require(response)
    }

    private func json(_ response: BridgeHTTPResponse) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    private static let payload = BridgeRelaunchPayload(pid: 7, buildId: "abc-1", windowCount: 3, tabCount: 9)

    @Test("health：帶 buildId／pid／userActive／idleSeconds")
    func health() throws {
        let (server, _) = makeServer()
        server.healthProvider = {
            BridgeHealth(buildId: "abc-1", pid: 7, userActive: false, idleSeconds: 42.5)
        }
        let body = json(try call(server, "GET", "/health"))
        #expect(body["ok"] as? Bool == true)
        #expect(body["version"] as? String == "m7-m2")
        #expect(body["buildId"] as? String == "abc-1")
        #expect(body["pid"] as? Int == 7)
        #expect(body["userActive"] as? Bool == false)
        #expect(body["idleSeconds"] as? Double == 42.5)
    }

    @Test("health 的預設來源：真的 pid；從未互動時仍然是合法 JSON")
    func defaultHealth() throws {
        let (server, _) = makeServer()
        let response = try call(server, "GET", "/health")
        #expect(response.status == 200)
        #expect(json(response)["pid"] as? Int == Int(ProcessInfo.processInfo.processIdentifier))
        #expect(json(response)["userActive"] is Bool)
    }

    @Test("POST /app/relaunch：200 與 409")
    func relaunch() throws {
        let (server, log) = makeServer(.success(Self.payload))
        let ok = try call(server, "POST", "/app/relaunch",
                          #"{"force":true,"idleSeconds":5,"activate":true}"#)
        #expect(ok.status == 200)
        #expect(try JSONDecoder().decode(BridgeRelaunchPayload.self, from: ok.body) == Self.payload)
        #expect(json(ok)["status"] as? String == "relaunching")
        #expect(try call(server, "POST", "/app/relaunch").status == 200)
        #expect(log.requests == [BridgeRelaunchRequest(force: true, idleSeconds: 5, activate: true),
                                 BridgeRelaunchRequest()])

        let (busy, _) = makeServer(.failure(BridgeActionError(status: 409, message: "download in progress")))
        let rejected = try call(busy, "POST", "/app/relaunch", "{}")
        #expect(rejected.status == 409)
        #expect(json(rejected)["error"] as? String == "download in progress")
    }

    @Test("body：預設值、夾到 300；壞的一律 400，而且不會重啟")
    func body() throws {
        func parse(_ text: String) throws -> BridgeRelaunchRequest {
            try BridgeRelaunchRequest.parse(Data(text.utf8))
        }
        #expect(try parse("") == BridgeRelaunchRequest(force: false, idleSeconds: 20, activate: false))
        #expect(try parse(#"{"idleSeconds":0}"#).idleSeconds == 0)
        #expect(try parse(#"{"idleSeconds":9999}"#).idleSeconds == 300)

        let (server, log) = makeServer(.success(Self.payload))
        for text in ["{", "[]", "null", #"{"idleSeconds":-1}"#, #"{"idleSeconds":NaN}"#,
                     #"{"idleSeconds":"5"}"#, #"{"idleSeconds":true}"#, #"{"idleSeconds":null}"#,
                     #"{"force":1}"#, #"{"activate":"yes"}"#, #"{"forced":true}"#] {
            #expect(try call(server, "POST", "/app/relaunch", text).status == 400, "\(text)")
            #expect(throws: BridgeBodyError.self, "\(text)") { try parse(text) }
        }
        #expect(log.requests.isEmpty)
    }

    @Test("方法白名單：只收 POST，要 token；GET → 405 Allow: POST")
    func methods() throws {
        #expect(BridgeRoute(method: "POST", path: "/app/relaunch/") == .relaunchApp)
        #expect(BridgeRoute.allowedMethods(for: "/app/relaunch") == "POST")

        func validate(_ method: String, token: String = "t") -> BridgeHTTPResponse? {
            BridgeSecurity.validate(
                request: BridgeRequest(method: method, path: "/app/relaunch",
                                       headers: ["host": "127.0.0.1", "authorization": "Bearer \(token)"]),
                expectedToken: "t", port: 19222)
        }
        #expect(validate("POST") == nil)
        #expect(validate("POST", token: "x")?.status == 401)
        #expect(validate("DELETE")?.allow == "POST")

        let (server, log) = makeServer(.success(Self.payload))
        let get = try call(server, "GET", "/app/relaunch")
        #expect(get.status == 405)
        #expect(get.allow == "POST")
        #expect(try call(server, "GET", "/app/nope").status == 404)
        #expect(log.requests.isEmpty)
    }
}
