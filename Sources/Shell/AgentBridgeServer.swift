import AppKit
import Browser
import Foundation
import Network

/// 本機 Agent Bridge（M4 M2）：`127.0.0.1:19222`，Bearer token。
/// 寫操作只有：M3 的 `PATCH /pins/:id`（只改 pin 的 status／note），與 M5 M1 的
/// `POST /tabs`、`POST /tabs/:id/release`、`DELETE /tabs/:id`（只碰 Autopilot 分頁），
/// M5 M2 的 `POST /tabs/:id/act`（結構化動作，只對 Autopilot 分頁生效），以及 M6 M2 的
/// `POST /tabs/:id/viewport`（同樣只對 Autopilot 分頁）與 `POST /window/dock`（搬視窗），
/// 以及 `POST /app/relaunch`（重啟到最新 build，忙碌時 409）。
/// M7 M1 的 `console`／`network`／`network/:reqId/body` 與 M7 M2 的 `inspect`／`audit`／`storage`
/// 全部唯讀。
///
/// 這一層**只搬 bytes**：解析、驗證、回應格式全部在 `Browser/BridgeHTTP.swift`
/// （可以不開 socket 就測）。這裡做的是 socket 生命週期、逾時、併發上限，
/// 與把路由交給主執行緒上的 `AgentContextProvider`。
///
/// 為甚麼整個跑在主佇列：所有資料（分頁、console 環、JS 執行、截圖）本來就只能
/// 在主執行緒碰。請求量是「Agent 偶爾問一下」，不值得為它多一條執行緒與一層鎖。
/// 所有 I/O 都是非同步回呼，不會卡住 UI。
@MainActor
final class AgentBridgeServer {

    /// 同時開著的連線上限。超過直接關掉新的 —— 本機只有 Agent 在用，
    /// 有幾十條同時來就是有東西在亂打。
    static let maxConnections = 16

    /// 一條連線由接受到回應送完的時間上限（含 `/active` 的 JS 1.5 秒）。
    /// M5 M2：`act` 的 `wait` 最長 5 秒、`type` 最多兩趟 JS，10 秒確保不會跟 socket 逾時賽跑。
    static let connectionTimeout: TimeInterval = 10

    static let version = "m7-m2"

    let config: BridgeConfig
    private let provider: () -> AgentContextProvider?

    /// 分頁 ID → 擁有它的視窗（不一定是前面那一個）。找不到就退回 `provider`。
    var tabProvider: @MainActor (UUID) -> AgentContextProvider? = {
        WindowManager.shared.agentContext(forTab: $0)
    }

    /// 停靠視窗；回被停靠視窗的語境與位置。可注入：測試不搬真的視窗。
    var dockWindow: @MainActor (BridgeWindowDockRequest)
        -> (provider: AgentContextProvider, placement: DockPlacement)? = { request in
            WindowManager.shared.dockWindow(
                anchorPID: request.anchorPID.map { pid_t($0) },
                anchorBundleID: request.anchorBundleID,
                side: request.side,
                width: request.width.map { CGFloat($0) },
                viewport: request.profile,
                newWindow: request.newWindow,
                activate: request.activate,
                willOpenTab: request.url != nil
            ).map { ($0.controller.agentContext, $0.placement) }
        }

    /// 正在跑的 build。**啟動時就要讀**（見 `init`）：重新 build 會換掉磁碟上的
    /// `Info.plist`，若到那時才第一次讀，就會把新 build 的 ID 當成自己的。
    static let buildID = Bundle.main.object(forInfoDictionaryKey: "ScopeBuildID") as? String

    var healthProvider: @MainActor () -> BridgeHealth = {
        let status = WindowManager.shared.relaunchStatus()
        let idle = status.secondsSinceLastUserInteraction
        let appPath = Bundle.main.bundlePath
        return BridgeHealth(version: AgentBridgeServer.version,
                            buildId: AgentBridgeServer.buildID,
                            pid: ProcessInfo.processInfo.processIdentifier,
                            userActive: status.isAppActive,
                            // JSON 沒有 infinity。
                            idleSeconds: idle.isFinite ? idle : nil,
                            appPath: appPath.hasSuffix(".app") ? appPath : nil)
    }

    var relaunchApp: @MainActor (BridgeRelaunchRequest) -> Result<BridgeRelaunchPayload, BridgeActionError> = {
        WindowManager.shared.requestRelaunch($0)
    }

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private var token = ""
    /// token 檔是我們寫的（`stop` 只刪自己寫的那一份）。
    private var wroteToken = false

    private(set) var isReady = false

    /// 每條連線的狀態。
    @MainActor
    private final class Connection {
        let connection: NWConnection
        var buffer = Data()
        var responding = false
        var finished = false
        var timeout: DispatchWorkItem?

        init(_ connection: NWConnection) {
            self.connection = connection
        }
    }

    init(config: BridgeConfig, provider: @escaping () -> AgentContextProvider?) {
        self.config = config
        self.provider = provider
        _ = Self.buildID
    }

    // MARK: - 生命週期

    /// 啟動。任何失敗都只寫 log，**不影響 app 啟動**（port 被佔、token 寫不進去）。
    func start() {
        guard listener == nil else { return }
        guard config.enabled else {
            NSLog("[bridge] 未啟動：%@", config.disabledReason ?? "停用")
            return
        }
        guard let port = NWEndpoint.Port(rawValue: config.port) else { return }

        do {
            token = try BridgeToken.generate()
        } catch {
            NSLog("[bridge] 未啟動：無法產生 token（%@）", String(describing: error))
            return
        }

        let parameters = NWParameters.tcp
        // 只綁 loopback：別台機連不到，跟防火牆設定無關。
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            // port 只放在 `requiredLocalEndpoint`：`NWListener(using:on:)` 再給一次
            // port 會得到 EINVAL（實測），而只給 `on:` 又會綁到所有介面。
            listener = try NWListener(using: parameters)
        } catch {
            NSLog("[bridge] 未啟動：%@", String(describing: error))
            return
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                self.listenerStateChanged(state)
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener, self.isReady else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        self.listener = listener
        listener.start(queue: .main)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isReady = false
        for connection in connections.values {
            connection.timeout?.cancel()
            connection.connection.cancel()
        }
        connections.removeAll()
        // 只刪自己寫的、而且內容仍然是自己的 token（另一個實例可能已經接手）。
        if wroteToken, BridgeToken.readToken(at: config.tokenPath) == token {
            unlink(config.tokenPath.path)
        }
        wroteToken = false
    }

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            // 綁到了才寫 token：搶不到 port 的第二個實例不可以覆寫第一個的 token。
            do {
                try BridgeToken.writeToken(token, to: config.tokenPath)
                wroteToken = true
                isReady = true
                NSLog("[bridge] 已啟動：http://127.0.0.1:%d（token：%@）",
                      Int(config.port), config.tokenPath.path)
            } catch {
                NSLog("[bridge] token 寫不進 %@（%@）—— 關閉 bridge",
                      config.tokenPath.path, String(describing: error))
                stop()
            }
        case .failed(let error):
            NSLog("[bridge] 已停止：%@（port %d 可能已被佔用）",
                  String(describing: error), Int(config.port))
            stop()
        case .waiting(let error):
            // 例如 port 被佔：不要在背景一直等，直接放手。
            NSLog("[bridge] 無法監聽 port %d：%@", Int(config.port), String(describing: error))
            stop()
        default:
            break
        }
    }

    // MARK: - 連線

    private func accept(_ nwConnection: NWConnection) {
        guard connections.count < Self.maxConnections else {
            nwConnection.cancel()
            return
        }
        let connection = Connection(nwConnection)
        connections[ObjectIdentifier(connection)] = connection

        let timeout = DispatchWorkItem { [weak self, weak connection] in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                self.respond(.error(status: 408, message: "request timeout"), on: connection)
            }
        }
        connection.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectionTimeout, execute: timeout)

        nwConnection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                switch state {
                case .failed, .cancelled:
                    self.finish(connection)
                default:
                    break
                }
            }
        }
        nwConnection.start(queue: .main)
        receive(on: connection)
    }

    private func receive(on connection: Connection) {
        connection.connection.receive(minimumIncompleteLength: 1,
                                      maximumLength: BridgeHTTPParser.maxRequestSize + 1) {
            [weak self, weak connection] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, let connection, !connection.finished else { return }
                if let data { connection.buffer.append(data) }
                switch BridgeHTTPParser.parse(connection.buffer) {
                case .incomplete:
                    if isComplete || error != nil {
                        self.finish(connection)
                    } else {
                        self.receive(on: connection)
                    }
                case .failure(let response):
                    self.respond(response, on: connection)
                case .complete(let request):
                    self.handle(request, on: connection)
                }
            }
        }
    }

    private func respond(_ response: BridgeHTTPResponse, on connection: Connection) {
        guard !connection.finished, !connection.responding else { return }
        connection.responding = true
        connection.timeout?.cancel()
        // 保持寫入逾時：若對端停止讀資料，連線槽仍會被強制回收。
        let sendTimeout = DispatchWorkItem { [weak self, weak connection] in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                self.finish(connection)
            }
        }
        connection.timeout = sendTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectionTimeout, execute: sendTimeout)
        connection.connection.send(content: response.serialized(),
                                   contentContext: .finalMessage,
                                   isComplete: true,
                                   completion: .contentProcessed { [weak self, weak connection] _ in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                self.finish(connection)
            }
        })
    }

    private func finish(_ connection: Connection) {
        guard !connection.finished else { return }
        connection.finished = true
        connection.timeout?.cancel()
        connection.connection.cancel()
        connections.removeValue(forKey: ObjectIdentifier(connection))
    }

    // MARK: - 路由

    private func handle(_ request: BridgeRequest, on connection: Connection) {
        if let rejection = BridgeSecurity.validate(request: request,
                                                   expectedToken: token,
                                                   port: config.port) {
            respond(rejection, on: connection)
            return
        }
        route(request) { [weak self, weak connection] response in
            guard let self, let connection else { return }
            self.respond(response, on: connection)
        }
    }

    /// 已通過安全閘的請求 → 回應。`internal` 給測試直接呼叫。
    func route(_ request: BridgeRequest,
               completion: @escaping @MainActor (BridgeHTTPResponse) -> Void) {
        let route = BridgeRoute(method: request.method, path: request.path)
        if route == .health {
            return completion(.json(body: healthProvider()))
        }
        // App 級動作：一個視窗都沒有也要做得到，所以排在 `provider()` 之前。
        if route == .relaunchApp {
            return completion(relaunch(request.body))
        }
        if route == .notFound {
            // GET 一律過安全閘，所以「路徑存在但不收 GET」要在這裡分出來。
            let allow = BridgeRoute.allowedMethods(for: request.path)
            if request.method == "GET", allow != "GET" {
                return completion(.error(status: 405, message: "method not allowed", allow: allow))
            }
            return completion(.error(status: 404, message: "not found"))
        }
        guard let provider = route.tabID.flatMap({ tabProvider($0) }) ?? provider() else {
            return completion(.error(status: 503, message: "no browser window"))
        }

        switch route {
        case .tabs:
            completion(.json(body: provider.tabs()))
        case .active:
            provider.activeContext { context in
                guard let context else {
                    return completion(.error(status: 503, message: "no active tab"))
                }
                completion(.json(body: context))
            }
        case .activeErrors:
            guard let payload = provider.activeErrors() else {
                return completion(.error(status: 503, message: "no active tab"))
            }
            completion(.json(body: payload))
        case .activeScreenshot:
            switch provider.activeScreenshotPNG() {
            case .success(let data):
                completion(.png(data: data))
            case .failure(let error):
                completion(.error(status: error.status, message: error.message))
            }
        case .createTab:
            let body: BridgeCreateTabRequest
            do {
                body = try BridgeCreateTabRequest.parse(request.body)
            } catch BridgeCreateTabRequest.ParseError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid body"))
            }
            switch provider.createTab(url: body.url, background: body.background, viewport: body.profile,
                                      control: body.control) {
            case .success(let info):
                completion(.json(status: 201, body: info))
            case .failure(let error):
                completion(.error(status: error.status, message: error.message))
            }
        case .viewportTab(let id):
            let body: BridgeViewportRequest
            do {
                body = try BridgeViewportRequest.parse(request.body)
            } catch BridgeBodyError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid body"))
            }
            switch provider.setViewport(id: id, profile: body.profile, resizeWindow: body.resizeWindow) {
            case .success(let payload):
                completion(.json(body: payload))
            case .failure(let error):
                completion(.error(status: error.status, message: error.message))
            }
        case .dockWindow:
            let body: BridgeWindowDockRequest
            do {
                body = try BridgeWindowDockRequest.parse(request.body)
            } catch BridgeBodyError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid body"))
            }
            completion(dock(body, provider: provider))
        case .tabContext(let id):
            provider.tabContext(id: id) { context in
                guard let context else {
                    return completion(.error(status: 404, message: "no such tab"))
                }
                completion(.json(body: context))
            }
        case .tabErrors(let id):
            guard let payload = provider.tabErrors(id: id) else {
                return completion(.error(status: 404, message: "no such tab"))
            }
            completion(.json(body: payload))
        case .tabScreenshot(let id):
            switch provider.tabScreenshotPNG(id: id) {
            case .success(let data):
                completion(.png(data: data))
            case .failure(let error):
                completion(.error(status: error.status, message: error.message))
            }
        case .deleteTab(let id):
            switch provider.deleteTab(id: id) {
            case .success(let closed):
                completion(.json(body: BridgeDeleteTabResult(id: closed)))
            case .failure(let error):
                completion(.error(status: error.status, message: error.message))
            }
        case .releaseTab(let id):
            switch provider.releaseTab(id: id) {
            case .success(let info):
                completion(.json(body: info))
            case .failure(let error):
                completion(.error(status: error.status, message: error.message))
            }
        case .activeConsole, .tabConsole:
            let query: BridgeConsoleQuery
            do {
                query = try BridgeConsoleQuery.parse(request.queryItems)
            } catch BridgeBodyError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid query"))
            }
            guard let payload = provider.consolePayload(tabID: route.tabID, query: query) else {
                return completion(Self.missingTab(route))
            }
            completion(.json(body: payload))
        case .activeNetwork, .tabNetwork:
            let query: BridgeNetworkQuery
            do {
                query = try BridgeNetworkQuery.parse(request.queryItems)
            } catch BridgeBodyError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid query"))
            }
            guard let payload = provider.networkPayload(tabID: route.tabID, query: query) else {
                return completion(Self.missingTab(route))
            }
            completion(.json(body: payload))
        case .tabNetworkBody(let id, let requestID):
            provider.networkBody(tabID: id, requestID: requestID) { payload in
                guard let payload else {
                    return completion(.error(status: 404, message: "no such tab or request \(requestID)"))
                }
                completion(.json(body: payload))
            }
        case .activeInspect, .tabInspect:
            let target: BridgeInspectTarget
            do {
                target = try BridgeInspectTarget.parse(request.queryItems)
            } catch BridgeBodyError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid query"))
            }
            provider.inspect(tabID: route.tabID, target: target) { payload in
                completion(payload.map { BridgeHTTPResponse.json(body: $0) } ?? Self.missingTab(route))
            }
        case .activeAudit, .tabAudit:
            provider.audit(tabID: route.tabID) { payload in
                completion(payload.map { BridgeHTTPResponse.json(body: $0) } ?? Self.missingTab(route))
            }
        case .activeStorage, .tabStorage:
            provider.storage(tabID: route.tabID) { payload in
                completion(payload.map { BridgeHTTPResponse.json(body: $0) } ?? Self.missingTab(route))
            }
        case .tabSnapshot(let id):
            provider.tabSnapshot(id: id) { payload in
                guard let payload else {
                    return completion(.error(status: 404, message: "no such tab"))
                }
                completion(.json(body: payload))
            }
        case .actTab(let id):
            let action: BridgeActRequest
            do {
                action = try BridgeActRequest.parse(request.body)
            } catch BridgeActRequest.ParseError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid body"))
            }
            provider.act(id: id, action: action) { result in
                switch result {
                case .success(let payload):
                    completion(.json(body: payload))
                case .failure(let error):
                    completion(.error(status: error.status, message: error.message))
                }
            }
        case .pins:
            var status: PinStatus?
            if let raw = request.queryItems["status"], !raw.isEmpty, raw != "all" {
                guard let value = PinStatus(rawValue: raw) else {
                    return completion(.error(status: 400, message: "status must be open, done, wontfix or all"))
                }
                status = value
            }
            let url = request.queryItems["url"].flatMap { $0.isEmpty ? nil : $0 }
            completion(.json(body: provider.pinList(status: status, url: url)))
        case .pinShot(let id):
            guard let data = provider.pinShotPNG(id: id) else {
                return completion(.error(status: 404, message: "no screenshot for \(id)"))
            }
            completion(.png(data: data))
        case .patchPin(let id):
            let patch: BridgePinPatch
            do {
                patch = try BridgePinPatch.parse(request.body)
            } catch BridgePinPatch.ParseError.malformed(let message) {
                return completion(.error(status: 400, message: message))
            } catch {
                return completion(.error(status: 400, message: "invalid body"))
            }
            do {
                guard let pin = try provider.updatePin(id: id, patch: patch) else {
                    return completion(.error(status: 404, message: "no pin \(id)"))
                }
                completion(.json(body: BridgePinResult(pin: pin)))
            } catch {
                NSLog("[bridge] PATCH /pins/%@ 失敗：%@", id, String(describing: error))
                completion(.error(status: 500, message: "could not update pin"))
            }
        case .health, .relaunchApp, .notFound:
            break
        }
    }

    /// `/active/…` 沒有分頁是 503（視窗是空的）；`/tabs/:id/…` 是 404。
    private static func missingTab(_ route: BridgeRoute) -> BridgeHTTPResponse {
        route.tabID == nil ? .error(status: 503, message: "no active tab") : .error(status: 404, message: "no such tab")
    }

    private func relaunch(_ data: Data) -> BridgeHTTPResponse {
        let body: BridgeRelaunchRequest
        do {
            body = try BridgeRelaunchRequest.parse(data)
        } catch BridgeBodyError.malformed(let message) {
            return .error(status: 400, message: message)
        } catch {
            return .error(status: 400, message: "invalid body")
        }
        switch relaunchApp(body) {
        case .success(let payload): return .json(body: payload)
        case .failure(let error): return .error(status: error.status, message: error.message)
        }
    }

    private func dock(_ body: BridgeWindowDockRequest, provider: AgentContextProvider) -> BridgeHTTPResponse {
        // 配額要在動視窗之前查：否則被拒的請求會留下一個空的新視窗。
        if body.url != nil, let error = provider.autopilotQuotaError {
            return .error(status: error.status, message: error.message)
        }
        guard let docked = dockWindow(body) else {
            return .error(status: 503, message: "window cannot be docked (full screen or unavailable)")
        }
        var tabID: String?
        if let url = body.url {
            let lonelyBlankID = docked.provider.lonelyBlankTabID
            switch docked.provider.createTab(url: url, background: false, viewport: body.profile,
                                             resizeWindow: false, control: body.control) {
            case .success(let info):
                tabID = info.id
                if let lonelyBlankID {
                    docked.provider.closeInitialBlankTab(id: lonelyBlankID)
                }
            case .failure(let error):
                return .error(status: error.status, message: error.message)
            }
        }
        return .json(body: BridgeWindowDockResult(placement: docked.placement, newWindow: body.newWindow,
                                                  tabID: tabID))
    }
}
