import AppKit
import Browser
import Content

// M5 M2：互動元素快照（`GET /tabs/:id/snapshot`）與結構化動作（`POST /tabs/:id/act`）。
//
// 權限邊界：
// - 快照是唯讀的，任何活著的分頁都可以（前景、背景）。
// - 動作**只**對 Agent 駕駛中（`control.isAgentControlled`）、而且有引擎（非休眠）的分頁執行，否則 409。
// - 所有非同步動作（先跑定位 JS 才點擊／打字、`wait`）在回呼裡**重新檢查**控制權：
//   人類在中途 Takeover，動作立刻作廢（409），不會在人類手上補一下點擊。
// - 合成輸入直接走 `ContentSurface.send*`（→ `CefBrowserHost`），不經
//   `NSApplication.sendEvent`，所以不會誤觸 `AutopilotTakeover`。
extension AgentContextProvider {

    /// 定位 JS 的逾時（比 CEF 那一層的 2 秒早，與 `/active` 相同）。
    static let actScriptTimeout: TimeInterval = 1.5

    /// 指定分頁的互動快照。分頁不在：`nil`。休眠或 JS 失敗：`jsAvailable: false`。
    /// `completion` 一定會被呼叫一次。
    func tabSnapshot(id: UUID, timeout: TimeInterval = 1.5,
                     completion: @escaping @MainActor (BridgeSnapshotPayload?) -> Void) {
        guard let tab = store.tab(id: id) else { return completion(nil) }
        guard !(tab.surface is any DormantSurface) else {
            return completion(BridgeSnapshotPayload(tabID: tab.id, url: tab.url.absoluteString,
                                                    title: tab.title, page: nil))
        }
        tab.surface.evaluateJavaScript(PageSnapshotScript.extractExpression, timeout: timeout) { raw in
            completion(BridgeSnapshotPayload(tabID: tab.id, url: tab.url.absoluteString,
                                             title: tab.title, page: PageSnapshotScript.parseSnapshot(raw)))
        }
    }

    /// 執行一個結構化動作。`completion` 一定會被呼叫一次。
    ///
    /// M7 M1：成功時附上動作期間新冒出來的錯誤（`newErrors`）。會引發頁面活動的動作
    /// 先等 `actErrorSettleDelay`（點擊之後的 fetch 失敗、handler 拋錯通常在這個時間內出現）。
    func act(id: UUID, action: BridgeActRequest,
             completion done: @escaping @MainActor (Result<BridgeActResult, TabControlError>) -> Void) {
        let tab: TabModel
        switch drivableTab(id) {
        case .success(let value): tab = value
        case .failure(let error): return done(.failure(error))
        }
        let surface = tab.surface
        let completion = attachingNewErrors(
            id: id, cursors: devTools.currentCursors(for: id),
            settle: action.triggersPageActivity ? actErrorSettleDelay : 0, done)

        func succeed() {
            completion(.success(BridgeActResult(tabID: id, action: action.name, url: tab.url.absoluteString)))
        }
        func fail(_ error: TabControlError) { completion(.failure(error)) }
        /// 合成輸入回 false = 引擎不在（未建立或剛被關）。
        func check(_ sent: Bool) -> Bool {
            if !sent { fail(.actionFailed("browser not ready")) }
            return sent
        }

        switch action {
        case .navigate(let url):
            surface.load(url)
            completion(.success(BridgeActResult(tabID: id, action: action.name, url: url.absoluteString)))
        case .reload:
            surface.reload()
            succeed()
        case .back:
            surface.goBack()
            succeed()
        case .forward:
            surface.goForward()
            succeed()
        case .press(let key):
            let codes = key.codes
            guard check(surface.sendKeyPress(windowsKeyCode: codes.windowsKeyCode,
                                             nativeKeyCode: codes.nativeKeyCode,
                                             character: codes.character, modifiers: 0))
            else { return }
            succeed()
        case .wait(let ms):
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return fail(.notFound) }
                    if let error = self.stillDriving(id, surface: surface) { return fail(error) }
                    succeed()
                }
            }
        case .scroll(let dx, let dy, let ref):
            // 對外的語義與 `window.scrollBy` 一致（正 dy = 往下），CEF 的滾輪 delta 相反。
            guard let ref else {
                let bounds = surface.view.bounds
                let x = bounds.width >= 2 ? Int(bounds.midX) : 200
                let y = bounds.height >= 2 ? Int(bounds.midY) : 200
                guard check(surface.sendMouseWheel(x: x, y: y, deltaX: -dx, deltaY: -dy)) else { return }
                return succeed()
            }
            locate(id: id, surface: surface, ref: ref, flash: false, fail: fail) { element in
                if dx != 0 || dy != 0 {
                    guard check(surface.sendMouseWheel(x: element.x, y: element.y, deltaX: -dx, deltaY: -dy))
                    else { return }
                }
                succeed()
            }
        case .click(let ref):
            locate(id: id, surface: surface, ref: ref, flash: true, fail: fail) { element in
                guard !element.disabled else { return fail(.actionFailed("element is disabled")) }
                guard check(surface.sendMouseClick(x: element.x, y: element.y, clickCount: 1)) else { return }
                succeed()
            }
        case .type(let ref, let text, let clear, let submit):
            func typeText() {
                if !text.isEmpty {
                    guard check(surface.sendTextInput(text)) else { return }
                }
                if submit {
                    let enter = BridgeKey.enter.codes
                    guard check(surface.sendKeyPress(windowsKeyCode: enter.windowsKeyCode,
                                                     nativeKeyCode: enter.nativeKeyCode,
                                                     character: enter.character, modifiers: 0))
                    else { return }
                }
                succeed()
            }
            // `clear`：由定位 JS 直接 focus + 全選（不點擊 —— 點擊與 JS 走不同的
            // IPC 通道，點擊若晚到會把選取收合，Backspace 就只刪一個字），
            // 再送一下真實的 Backspace，受控輸入框（React／Vue）也會同步。
            // 不 `clear`：真實點擊取得焦點（觸發頁面的 click／focus 處理）。
            locate(id: id, surface: surface, ref: ref, flash: true, clearInput: clear, fail: fail) { element in
                guard !element.disabled else { return fail(.actionFailed("element is disabled")) }
                if clear {
                    let backspace = BridgeKey.backspace.codes
                    guard check(surface.sendKeyPress(windowsKeyCode: backspace.windowsKeyCode,
                                                     nativeKeyCode: backspace.nativeKeyCode,
                                                     character: backspace.character, modifiers: 0))
                    else { return }
                } else {
                    guard check(surface.sendMouseClick(x: element.x, y: element.y, clickCount: 1)) else { return }
                }
                typeText()
            }
        }
    }

    // MARK: - 內部

    /// 包一層 completion：成功時（settle 之後）附上游標之後的新錯誤。失敗原樣立刻回。
    /// 分頁在 settle 期間被關掉：`deltaErrors` 回 nil，動作本身仍然算成功。
    private func attachingNewErrors(
        id: UUID, cursors: (consoleSeq: UInt64, networkSeq: UInt64), settle: TimeInterval,
        _ done: @escaping @MainActor (Result<BridgeActResult, TabControlError>) -> Void
    ) -> @MainActor (Result<BridgeActResult, TabControlError>) -> Void {
        { @MainActor [weak self] result in
            guard case .success(let payload) = result else { return done(result) }
            let deliver = { @MainActor in
                var payload = payload
                payload.newErrors = self?.devTools.deltaErrors(for: id, sinceConsoleSeq: cursors.consoleSeq,
                                                               sinceNetworkSeq: cursors.networkSeq)
                done(.success(payload))
            }
            guard settle > 0 else { return deliver() }
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                MainActor.assumeIsolated { deliver() }
            }
        }
    }

    /// 動作的前置條件：分頁在（404）、由 Agent 駕駛（409）、有引擎（409）。
    private func drivableTab(_ id: UUID) -> Result<TabModel, TabControlError> {
        guard let tab = store.tab(id: id) else { return .failure(.notFound) }
        guard tab.control.isAgentControlled else { return .failure(.controlRequired("tab is in manual control")) }
        guard !(tab.surface is any DormantSurface) else {
            return .failure(.controlRequired("tab is hibernated"))
        }
        return .success(tab)
    }

    /// 非同步回呼裡的重新檢查。`nil` = 仍然可以繼續。
    ///
    /// surface 也要是同一個：中途被休眠（或換了引擎）的話，定位到的座標屬於舊頁面。
    private func stillDriving(_ id: UUID, surface: any ContentSurface) -> TabControlError? {
        guard let tab = store.tab(id: id) else { return .notFound }
        guard tab.control.isAgentControlled else { return .controlRequired("aborted: user took over") }
        guard tab.surface === surface, !(tab.surface is any DormantSurface) else {
            return .controlRequired("aborted: tab was hibernated")
        }
        return nil
    }

    /// 跑定位 JS（捲入視口、可選光圈／全選），回呼時重新檢查控制權。
    private func locate(id: UUID, surface: any ContentSurface, ref: String, flash: Bool,
                        clearInput: Bool = false,
                        fail: @escaping @MainActor (TabControlError) -> Void,
                        then: @escaping @MainActor (LocatedElement) -> Void) {
        guard let script = PageSnapshotScript.locateExpression(ref: ref, flash: flash, clearInput: clearInput)
        else { return fail(.actionFailed("invalid ref")) }
        surface.evaluateJavaScript(script, timeout: Self.actScriptTimeout) { [weak self] raw in
            guard let self else { return fail(.notFound) }
            if let error = self.stillDriving(id, surface: surface) { return fail(error) }
            switch PageSnapshotScript.parseLocate(raw) {
            case .found(let element): then(element)
            case .failed(let message): fail(.actionFailed(message))
            }
        }
    }
}
