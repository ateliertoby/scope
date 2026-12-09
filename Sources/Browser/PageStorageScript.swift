import Foundation

// M7 M2：唯讀 storage／cookie 摘要（`GET /tabs/:id/storage`）。
//
// 隱私紅線（全部在 Swift 端執行，頁面改寫 JS 也繞不過）：
// - localStorage／sessionStorage：key + 值的 UTF-8 bytes；敏感 key（`DevToolsRedaction.isSensitiveKey`）
//   **沒有** preview，其餘 preview 最多 80 字、再經 `redactBody` 遮 JSON／表單裡的敏感欄位。
// - cookie（CDP `Network.getCookies`）：只回中繼資料，**從不**解碼 `value`。

public struct StorageItem: Codable, Sendable, Equatable {
    public let key: String
    /// 值的 UTF-8 bytes。
    public let bytes: Int
    /// 值的開頭（≤ 80 字，已脫敏）。敏感 key 永遠是 `nil`。
    public let preview: String?
    public let redacted: Bool

    public init(key: String, bytes: Int, preview: String?, redacted: Bool) {
        self.key = key
        self.bytes = bytes
        self.preview = preview
        self.redacted = redacted
    }
}

/// 一個 Web Storage 區（`localStorage` 或 `sessionStorage`）。
public struct StorageArea: Codable, Sendable, Equatable {
    /// `false`：讀不到（`SecurityError`：`about:blank`、sandbox iframe、停用 storage）。
    public let available: Bool
    public let error: String?
    /// 實際的 key 總數（可以多過 `items`）。
    public let count: Int
    /// 所有值的 UTF-8 bytes 合計。
    public let totalBytes: Int
    public let truncated: Bool
    public let items: [StorageItem]

    public init(available: Bool, error: String? = nil, count: Int = 0, totalBytes: Int = 0,
                truncated: Bool = false, items: [StorageItem] = []) {
        self.available = available
        self.error = error
        self.count = count
        self.totalBytes = totalBytes
        self.truncated = truncated
        self.items = items
    }
}

/// cookie 的中繼資料。**刻意沒有 `value` 欄位。**
public struct CookieInfo: Codable, Sendable, Equatable {
    public let name: String
    public let domain: String
    public let path: String
    /// name + value 的長度（CDP 的 `size`）。
    public let size: Int
    public let httpOnly: Bool
    public let secure: Bool
    public let sameSite: String?
    public let session: Bool
    /// Unix 秒；session cookie 是 `nil`。
    public let expires: Double?

    public init(name: String, domain: String, path: String, size: Int, httpOnly: Bool, secure: Bool,
                sameSite: String?, session: Bool, expires: Double?) {
        self.name = name
        self.domain = domain
        self.path = path
        self.size = size
        self.httpOnly = httpOnly
        self.secure = secure
        self.sameSite = sameSite
        self.session = session
        self.expires = expires
    }
}

/// `GET …/storage` 的回應。
public struct BridgeStoragePayload: Codable, Sendable, Equatable {
    public let tabId: String
    public let url: String
    public let jsAvailable: Bool
    public let localStorage: StorageArea?
    public let sessionStorage: StorageArea?
    /// `nil` = 取不到（非 http(s) 頁面、引擎未就緒、分頁休眠），原因在 `cookiesNote`。
    public let cookies: [CookieInfo]?
    public let cookiesNote: String?

    public init(tabID: UUID, url: String, page: PageStorageResult?, cookies: [CookieInfo]?,
                cookiesNote: String?) {
        self.tabId = tabID.uuidString
        self.url = url
        self.jsAvailable = page != nil
        self.localStorage = page?.localStorage
        self.sessionStorage = page?.sessionStorage
        self.cookies = cookies
        self.cookiesNote = cookiesNote
    }
}

public struct PageStorageResult: Sendable, Equatable {
    public let localStorage: StorageArea
    public let sessionStorage: StorageArea
}

public enum PageStorageScript {

    public static let maxItems = 200
    public static let maxPreviewLength = 80
    /// 頁面送來的原文長度：先在較長的片段上脫敏，再截到 80 字（避免截斷切開敏感欄位）。
    static let maxRawPreviewLength = 1_024
    public static let maxKeyLength = 200
    public static let maxCookies = 200
    static let maxErrorLength = 120

    /// 一個**表達式**（IIFE），回傳 JSON 字串。存取 `window.localStorage` 本身就可能拋
    /// `SecurityError`，所以每一區各自 try。
    public static let expression: String = """
    (function(){\
    var enc=null;try{enc=new TextEncoder();}catch(e){}\
    function len(s){s=String(s);return enc?enc.encode(s).length:s.length;}\
    function area(name){var s;try{s=window[name];}catch(e){return{available:false,error:String(e&&e.name||e).slice(0,\(maxErrorLength))};}\
    if(!s)return{available:false,error:"unavailable"};\
    var items=[],total=0,n=0;try{n=s.length;}catch(e){return{available:false,error:String(e&&e.name||e).slice(0,\(maxErrorLength))};}\
    for(var i=0;i<n;i++){var k=null,v="";try{k=s.key(i);v=s.getItem(k);}catch(e){continue;}\
    if(k==null)continue;v=v==null?"":String(v);var b=len(v);total+=b;\
    if(items.length<\(maxItems))items.push({key:String(k).slice(0,\(maxKeyLength)),bytes:b,preview:v.slice(0,\(maxRawPreviewLength))});}\
    return{available:true,count:n,totalBytes:total,items:items};}\
    return JSON.stringify({localStorage:area("localStorage"),sessionStorage:area("sessionStorage")});\
    })()
    """

    // MARK: - 解析

    /// 根不是物件 → nil（`jsAvailable: false`）。
    public static func parse(_ raw: String?) -> PageStorageResult? {
        guard let object = PageScriptJSON.object(raw) else { return nil }
        return PageStorageResult(localStorage: area(object["localStorage"]),
                                 sessionStorage: area(object["sessionStorage"]))
    }

    static func area(_ value: Any?) -> StorageArea {
        guard let dict = value as? [String: Any] else {
            return StorageArea(available: false, error: "unexpected response from page")
        }
        guard PageScriptJSON.bool(dict["available"]) == true else {
            return StorageArea(available: false,
                               error: PageScriptJSON.string(dict["error"], max: maxErrorLength) ?? "unavailable")
        }
        let list = dict["items"] as? [Any] ?? []
        let items = list.prefix(maxItems).compactMap { item -> StorageItem? in
            guard let item = item as? [String: Any],
                  let key = PageScriptJSON.string(item["key"], max: maxKeyLength) else { return nil }
            return self.item(key: key, bytes: PageScriptJSON.count(item["bytes"]),
                             rawPreview: item["preview"] as? String)
        }
        let count = max(PageScriptJSON.count(dict["count"]), items.count)
        return StorageArea(available: true, count: count, totalBytes: PageScriptJSON.count(dict["totalBytes"]),
                           truncated: count > items.count, items: items)
    }

    /// 敏感 key：不給 preview。其他：先脫敏（JSON／表單欄位、被截斷的結尾欄位、JWT）再截到 80 字、單行化。
    static func item(key: String, bytes: Int, rawPreview: String?) -> StorageItem {
        guard !DevToolsRedaction.isSensitiveKey(key) else {
            return StorageItem(key: key, bytes: bytes, preview: nil, redacted: true)
        }
        let preview = rawPreview.map { raw -> String in
            let source = String(raw.prefix(maxRawPreviewLength))
            let redacted = looksLikeJWT(source) ? DevToolsRedaction.placeholder
                : redactTrailingField(DevToolsRedaction.redactBody(source))
            return String(redacted.prefix(maxPreviewLength))
                .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        return StorageItem(key: key, bytes: bytes, preview: preview, redacted: false)
    }

    /// 截斷後最後一個沒有收尾的 JSON 字串欄位：`…,"token":"abc` → `…,"token":"[REDACTED]`。
    private static let trailingField = #""([^"\\]{1,128})"\s*:\s*"((?:[^"\\]|\\.)*)$"#

    static func redactTrailingField(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: trailingField),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let keyRange = Range(match.range(at: 1), in: text),
              let valueRange = Range(match.range(at: 2), in: text),
              DevToolsRedaction.isSensitiveKey(String(text[keyRange]))
        else { return text }
        return text.replacingCharacters(in: valueRange, with: DevToolsRedaction.placeholder)
    }

    /// `eyJ…` 三段 base64url：整個值就是一個 JWT。
    static func looksLikeJWT(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
        return trimmed.hasPrefix("eyJ") && trimmed.split(separator: ".").count >= 2
    }

    // MARK: - Cookie（CDP）

    /// `Network.getCookies` 的 params：`{"urls":["<url>"]}`。只有 http(s) 頁面有 cookie 可問。
    public static func cookieParams(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false,
              let data = try? JSONSerialization.data(withJSONObject: ["urls": [url.absoluteString]])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// CDP 結果 → cookie 中繼資料（**不讀 `value`**）。解析失敗回 `nil`。
    public static func parseCookies(_ resultJSON: String?) -> [CookieInfo]? {
        guard let object = PageScriptJSON.object(resultJSON), let list = object["cookies"] as? [Any] else {
            return nil
        }
        return list.prefix(maxCookies).compactMap { item -> CookieInfo? in
            guard let dict = item as? [String: Any],
                  let name = PageScriptJSON.string(dict["name"], max: maxKeyLength) else { return nil }
            let session = PageScriptJSON.bool(dict["session"]) ?? false
            let expires = PageScriptJSON.double(dict["expires"]).flatMap { $0 > 0 ? $0 : nil }
            return CookieInfo(name: name,
                              domain: PageScriptJSON.string(dict["domain"], max: maxKeyLength) ?? "",
                              path: PageScriptJSON.string(dict["path"], max: maxKeyLength) ?? "/",
                              size: PageScriptJSON.count(dict["size"]),
                              httpOnly: PageScriptJSON.bool(dict["httpOnly"]) ?? false,
                              secure: PageScriptJSON.bool(dict["secure"]) ?? false,
                              sameSite: PageScriptJSON.string(dict["sameSite"], max: 16),
                              session: session,
                              expires: session ? nil : expires)
        }
    }
}
