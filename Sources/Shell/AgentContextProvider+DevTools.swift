import Browser
import Content
import Foundation

// M7 M1：Agent 原生 DevTools 的讀取端點（`console`、`network`、`network/:reqId/body`）。
// M7 M2：`inspect`（元素版面診斷）、`audit`（網站體檢）、`storage`（storage／cookie 摘要）。
//
// 全部唯讀，前景、背景分頁都可以，**不需要**控制權 —— 與 `errors` 同一個權限等級。
// body 只經 CDP `Network.getResponseBody`／`getRequestPostData` 取回，脫敏與截斷規則在
// `Browser/DevToolsStore.swift`（不開 CEF 就測得到）。
extension AgentContextProvider {

    /// 取 body 的 CDP 逾時（兩趟最多 3 秒，遠低於 bridge 的 10 秒連線上限）。
    static let networkBodyTimeout: TimeInterval = 1.5

    /// `nil` = 沒有分頁（`id == nil` 時指目前分頁）。
    private func devToolsTab(_ id: UUID?) -> TabModel? {
        id.map { store.tab(id: $0) } ?? store.activeTab
    }

    func consolePayload(tabID: UUID?, query: BridgeConsoleQuery) -> BridgeConsolePayload? {
        guard let tab = devToolsTab(tabID) else { return nil }
        return BridgeConsolePayload(tabID: tab.id, url: tab.url.absoluteString, level: query.level,
                                    entries: devTools.consoleEntries(for: tab.id, level: query.level,
                                                                     limit: query.limit))
    }

    func networkPayload(tabID: UUID?, query: BridgeNetworkQuery) -> BridgeNetworkPayload? {
        guard let tab = devToolsTab(tabID) else { return nil }
        return BridgeNetworkPayload(tabID: tab.id, url: tab.url.absoluteString,
                                    entries: devTools.networkEntries(for: tab.id, failedOnly: query.failedOnly,
                                                                     filter: query.filter, limit: query.limit))
    }

    /// 一條請求的 body。分頁或請求不在：`nil`（404）。`completion` 一定會被呼叫一次。
    func networkBody(tabID: UUID, requestID: String,
                     completion: @escaping @MainActor (BridgeNetworkBodyPayload?) -> Void) {
        guard let tab = store.tab(id: tabID),
              let entry = devTools.networkEntry(for: tabID, id: requestID) else { return completion(nil) }
        let surface = tab.surface
        let params = Self.requestIDParams(entry.cdpRequestID)
        let timeout = Self.networkBodyTimeout

        func finish(request: String?, response: (text: String, base64: Bool, truncated: Bool)?,
                    requestTruncated: Bool) {
            var note: String?
            if response == nil {
                note = entry.failed ? "request failed; no response body"
                    : "response body unavailable (evicted, still loading, or tab hibernated)"
            }
            completion(BridgeNetworkBodyPayload(tabID: tabID, entry: entry, requestBody: request,
                                                responseBody: response?.text,
                                                base64Encoded: response?.base64 ?? false,
                                                truncated: requestTruncated || (response?.truncated ?? false),
                                                note: note))
        }

        surface.executeDevToolsMethod("Network.getResponseBody", paramsJSON: params, timeout: timeout) { raw in
            let response = BridgeNetworkBodyPayload.parseBody(raw, key: "body")
            guard entry.hasPostData else {
                return finish(request: nil, response: response, requestTruncated: false)
            }
            surface.executeDevToolsMethod("Network.getRequestPostData", paramsJSON: params,
                                          timeout: timeout) { raw in
                let request = BridgeNetworkBodyPayload.parseBody(raw, key: "postData")
                finish(request: request?.text, response: response, requestTruncated: request?.truncated ?? false)
            }
        }
    }

    // MARK: - M7 M2

    /// 頁面腳本的逾時（與 `/active` 相同，比 CEF 那一層的 2 秒早）。
    static let pageScriptTimeout: TimeInterval = 1.5

    /// 有引擎可以跑 JS 的分頁（休眠卡片沒有 DOM）。
    private func isLive(_ tab: TabModel) -> Bool {
        !(tab.surface is any DormantSurface)
    }

    /// 元素診斷。分頁不在：`nil`。休眠或 JS 失敗：`found: false` + 原因。
    func inspect(tabID: UUID?, target: BridgeInspectTarget,
                 completion: @escaping @MainActor (BridgeInspectPayload?) -> Void) {
        guard let tab = devToolsTab(tabID) else { return completion(nil) }
        let url = tab.url.absoluteString
        guard isLive(tab), let script = PageInspectScript.expression(for: target) else {
            return completion(BridgeInspectPayload(tabID: tab.id, url: url, target: target,
                                                   element: PageInspectScript.parse(nil)))
        }
        tab.surface.evaluateJavaScript(script, timeout: Self.pageScriptTimeout) { raw in
            completion(BridgeInspectPayload(tabID: tab.id, url: url, target: target,
                                            element: PageInspectScript.parse(raw)))
        }
    }

    /// 網站體檢：頁面那一半（JS）+ Scope 觀測層的資源 + 目前錯誤數。分頁不在：`nil`。
    func audit(tabID: UUID?, completion: @escaping @MainActor (BridgeAuditPayload?) -> Void) {
        guard let tab = devToolsTab(tabID) else { return completion(nil) }
        let id = tab.id
        let latest = observation()?.latest
        let resources = BridgeAuditResources(resource: latest?.resources.tabs.first { $0.id == id },
                                             network: latest?.network.tabs.first { $0.id == id })
        func finish(_ page: PageAuditResult?) {
            // 錯誤數在 JS 回來之後才算：腳本執行期間冒出來的也算進去。
            completion(BridgeAuditPayload(tabID: id, url: tab.url.absoluteString, title: tab.title, page: page,
                                          resources: resources, errors: BridgeAuditErrors(errors(for: tab))))
        }
        guard isLive(tab) else { return finish(nil) }
        tab.surface.evaluateJavaScript(PageAuditScript.expression, timeout: Self.pageScriptTimeout) { raw in
            finish(PageAuditScript.parse(raw))
        }
    }

    /// storage／cookie 摘要。分頁不在：`nil`。cookie 只經 CDP 取中繼資料（值不解碼）。
    func storage(tabID: UUID?, completion: @escaping @MainActor (BridgeStoragePayload?) -> Void) {
        guard let tab = devToolsTab(tabID) else { return completion(nil) }
        let surface = tab.surface
        let url = tab.url
        guard isLive(tab) else {
            return completion(BridgeStoragePayload(tabID: tab.id, url: url.absoluteString, page: nil, cookies: nil,
                                                   cookiesNote: "tab is hibernated"))
        }
        surface.evaluateJavaScript(PageStorageScript.expression, timeout: Self.pageScriptTimeout) { raw in
            let page = PageStorageScript.parse(raw)
            guard let params = PageStorageScript.cookieParams(for: url) else {
                return completion(BridgeStoragePayload(tabID: tab.id, url: url.absoluteString, page: page,
                                                       cookies: nil, cookiesNote: "no cookies for non-http(s) pages"))
            }
            surface.executeDevToolsMethod("Network.getCookies", paramsJSON: params,
                                          timeout: Self.pageScriptTimeout) { result in
                let cookies = PageStorageScript.parseCookies(result)
                completion(BridgeStoragePayload(tabID: tab.id, url: url.absoluteString, page: page, cookies: cookies,
                                                cookiesNote: cookies == nil ? "cookies unavailable (engine not ready)" : nil))
            }
        }
    }

    /// `{"requestId": "<id>"}`，用 JSONSerialization 組（ID 來自引擎，不手拼字串）。
    private static func requestIDParams(_ id: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: ["requestId": id]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
