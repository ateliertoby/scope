import Browser
import Content
import Foundation

// M7 M1：Agent 原生 DevTools 的讀取端點（`console`、`network`、`network/:reqId/body`）。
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

    /// `{"requestId": "<id>"}`，用 JSONSerialization 組（ID 來自引擎，不手拼字串）。
    private static func requestIDParams(_ id: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: ["requestId": id]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
