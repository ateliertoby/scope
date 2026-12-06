import Foundation

// M5 M2：互動元素快照（`@e1`）與元素定位。
//
// 與 `PageContextScript` 同一個原則：JS 是**資料**，與它的回程解析放在一起。
// Bridge 永遠不執行呼叫者提供的 JS —— 唯一會被參數化的是 ref（`e<數字>`），
// 它先經 `isValidRef` 嚴格驗證，再以 JSON 字串字面值嵌入。

/// 快照裡的一個可互動元素。
public struct SnapshotElement: Codable, Sendable, Equatable {
    /// `"@e1"`……（本次快照內穩定；下一次快照重新分配）。
    public let ref: String
    public let tag: String
    public let role: String?
    public let type: String?
    public let label: String
    /// 密碼欄位永遠是 `""`。
    public let value: String?
    public let placeholder: String?
    public let href: String?
    public let disabled: Bool
    public let checked: Bool?
    /// 視口座標（元素中心）。
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(ref: String, tag: String, role: String? = nil, type: String? = nil, label: String,
                value: String? = nil, placeholder: String? = nil, href: String? = nil,
                disabled: Bool = false, checked: Bool? = nil,
                x: Int, y: Int, width: Int, height: Int) {
        self.ref = ref
        self.tag = tag
        self.role = role
        self.type = type
        self.label = label
        self.value = value
        self.placeholder = placeholder
        self.href = href
        self.disabled = disabled
        self.checked = checked
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// 頁面回傳的快照（未加上分頁中繼資料）。
public struct ExtractedPageSnapshot: Codable, Sendable, Equatable {
    public let viewportWidth: Int
    public let viewportHeight: Int
    public let scrollY: Int
    public let truncated: Bool
    public let elements: [SnapshotElement]

    public init(viewportWidth: Int, viewportHeight: Int, scrollY: Int, truncated: Bool,
                elements: [SnapshotElement]) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.scrollY = scrollY
        self.truncated = truncated
        self.elements = elements
    }
}

/// `GET /tabs/:id/snapshot` 的回應。
public struct BridgeSnapshotPayload: Codable, Sendable, Equatable {
    public let tabId: String
    public let url: String
    public let title: String
    public let jsAvailable: Bool
    public let viewportWidth: Int
    public let viewportHeight: Int
    public let scrollY: Int
    public let truncated: Bool
    public let elements: [SnapshotElement]

    /// 頁面讀不到（休眠、逾時）時 `page == nil`：`jsAvailable: false`、沒有元素。
    public init(tabID: UUID, url: String, title: String, page: ExtractedPageSnapshot?) {
        self.tabId = tabID.uuidString
        self.url = url
        self.title = title
        self.jsAvailable = page != nil
        self.viewportWidth = page?.viewportWidth ?? 0
        self.viewportHeight = page?.viewportHeight ?? 0
        self.scrollY = page?.scrollY ?? 0
        self.truncated = page?.truncated ?? false
        self.elements = page?.elements ?? []
    }
}

/// 定位到的元素（已捲入視口，座標是**新鮮的**視口中心）。
public struct LocatedElement: Codable, Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let tag: String
    public let disabled: Bool

    public init(x: Int, y: Int, width: Int, height: Int, tag: String, disabled: Bool) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.tag = tag
        self.disabled = disabled
    }
}

public enum LocateResult: Sendable, Equatable {
    case found(LocatedElement)
    case failed(String)
}

public enum PageSnapshotScript {

    public static let maxElements = 200
    public static let maxLabelLength = 120
    public static let maxValueLength = 200
    public static let maxHrefLength = 200
    static let maxShortFieldLength = 64
    static let maxErrorLength = 200

    /// 可互動元素的選擇器（順序 = 文件順序，由 `querySelectorAll` 決定）。
    public static let interactiveSelector = [
        "a[href]", "button", #"input:not([type="hidden"])"#, "textarea", "select", "summary",
        #"[role="button"]"#, #"[role="link"]"#, #"[role="textbox"]"#, #"[role="searchbox"]"#,
        #"[role="checkbox"]"#, #"[role="radio"]"#, #"[role="switch"]"#, #"[role="tab"]"#,
        #"[role="menuitem"]"#, #"[role="combobox"]"#,
        #"[contenteditable="true"]"#, #"[contenteditable=""]"#,
    ].joined(separator: ",")

    // MARK: - ref

    /// `@e1`／`e12`（1–5 位數字，不可以 0 開頭）。其他一律拒絕。
    public static func isValidRef(_ raw: String) -> Bool {
        normalizeRef(raw) != nil
    }

    /// `"@e12"`／`"e12"` → `"e12"`（`window.__scopeRefs` 的 key）。不合法回 nil。
    ///
    /// 逐個 byte 檢查而不是用正規表示式：這個字串之後會被嵌進 JS，
    /// 規則要簡單到一眼看得出沒有任何字元可以逃出字串字面值。
    public static func normalizeRef(_ raw: String) -> String? {
        var bytes = Array(raw.utf8)
        if bytes.first == UInt8(ascii: "@") { bytes.removeFirst() }
        guard bytes.count >= 2, bytes.count <= 6, bytes[0] == UInt8(ascii: "e") else { return nil }
        let digits = bytes.dropFirst()
        guard let first = digits.first, first >= UInt8(ascii: "1"), first <= UInt8(ascii: "9"),
              digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
        else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - 快照

    /// 一個**表達式**（IIFE），回傳 JSON 字串。每次執行都會**換掉**
    /// `window.__scopeRefs`（舊的 ref 一律變成 stale）。
    ///
    /// 隱私：密碼欄位的 `value` 永遠是 `""`（Swift 解析時再夾一次）。
    public static let extractExpression: String = """
    (function(){\
    var MAX=\(maxElements);\
    function clip(s,m){s=(s==null?"":String(s)).replace(/\\s+/g," ").trim();return s.length>m?s.slice(0,m):s;}\
    function opt(s,m){if(s==null)return null;s=String(s);return s.length>m?s.slice(0,m):s;}\
    function vis(el,r){if(r.width<1||r.height<1)return false;\
    if(el.closest&&el.closest('[aria-hidden="true"]'))return false;\
    var cs=window.getComputedStyle(el);if(!cs)return true;\
    if(cs.display==="none"||cs.visibility==="hidden"||cs.visibility==="collapse")return false;\
    if(parseFloat(cs.opacity)===0)return false;return true;}\
    function labelOf(el){var t=el.tagName;var v=el.getAttribute("aria-label");if(v&&v.trim())return v;\
    var lb=el.getAttribute("aria-labelledby");if(lb){var parts=lb.split(/\\s+/).map(function(id){var n=id&&document.getElementById(id);return n?(n.innerText||n.textContent||""):"";}).join(" ");if(parts.trim())return parts;}\
    if(el.labels&&el.labels.length){var lt=Array.prototype.map.call(el.labels,function(l){return l.innerText||l.textContent||"";}).join(" ");if(lt.trim())return lt;}\
    if(t==="INPUT"){var it=(el.type||"").toLowerCase();if((it==="button"||it==="submit"||it==="reset")&&el.value)return el.value;}\
    else if(t!=="TEXTAREA"&&t!=="SELECT"){var tx=el.innerText||el.textContent||"";if(tx.trim())return tx.length>2000?tx.slice(0,2000):tx;}\
    var keys=["title","alt","placeholder","name"];for(var i=0;i<keys.length;i++){var a=el.getAttribute(keys[i]);if(a&&a.trim())return a;}\
    return "";}\
    function valueOf(el){var t=el.tagName;\
    if(t==="INPUT"){var it=(el.type||"").toLowerCase();if(it==="password")return "";\
    if(it==="checkbox"||it==="radio"||it==="button"||it==="submit"||it==="reset"||it==="image"||it==="file")return null;\
    return opt(el.value,\(maxValueLength));}\
    if(t==="TEXTAREA"||t==="SELECT")return opt(el.value,\(maxValueLength));return null;}\
    function checkedOf(el){if(el.tagName==="INPUT"){var it=(el.type||"").toLowerCase();if(it==="checkbox"||it==="radio")return !!el.checked;}\
    var ac=el.getAttribute("aria-checked");if(ac==="true")return true;if(ac==="false")return false;\
    var r=el.getAttribute("role");if(r==="checkbox"||r==="radio"||r==="switch")return false;return null;}\
    var nodes;try{nodes=document.querySelectorAll(\(jsStringLiteral(interactiveSelector)));}catch(e){nodes=[];}\
    var refs={};var out=[];var seen=new Set();var cut=false;\
    for(var i=0;i<nodes.length;i++){var el=nodes[i];if(seen.has(el))continue;seen.add(el);\
    var r=el.getBoundingClientRect();if(!vis(el,r))continue;\
    if(out.length>=MAX){cut=true;break;}\
    var key="e"+(out.length+1);refs[key]=el;\
    var tag=el.tagName.toLowerCase();\
    var ty=(tag==="input"||tag==="button")?((el.type||"").toLowerCase()||null):null;\
    var href=(tag==="a"&&el.href)?opt(el.href,\(maxHrefLength)):null;\
    out.push({ref:"@"+key,tag:tag,role:el.getAttribute("role")||null,type:ty,\
    label:clip(labelOf(el),\(maxLabelLength)),value:valueOf(el),\
    placeholder:opt(el.getAttribute("placeholder"),\(maxLabelLength)),href:href,\
    disabled:!!el.disabled||el.getAttribute("aria-disabled")==="true",checked:checkedOf(el),\
    x:Math.round(r.left+r.width/2),y:Math.round(r.top+r.height/2),\
    width:Math.round(r.width),height:Math.round(r.height)});}\
    window.__scopeRefs=refs;\
    return JSON.stringify({viewportWidth:Math.round(window.innerWidth||0),\
    viewportHeight:Math.round(window.innerHeight||0),\
    scrollY:Math.round(window.scrollY||0),truncated:cut,elements:out});\
    })()
    """

    // MARK: - 定位

    /// 由 ref 找回元素、捲入視口中央、回傳新鮮的中心座標。ref 不合法回 nil。
    ///
    /// - `flash`：在元素上短暫畫一個 accent 光圈（`pointer-events:none`，不擋點擊），
    ///   讓旁觀的人看見 Agent 要操作哪裡。
    /// - `clearInput`：可編輯元素會被 `focus()` 並全選內容，之後一下 Backspace
    ///   就清空（經過真實的 key 事件，React／Vue 的受控輸入框也會同步狀態）。
    public static func locateExpression(ref: String, flash: Bool, clearInput: Bool = false) -> String? {
        guard let key = normalizeRef(ref) else { return nil }
        let flashJS = flash ? """
        try{var d=document.createElement("div");d.setAttribute("aria-hidden","true");\
        d.style.cssText="position:fixed;box-sizing:border-box;left:"+(r.left-3)+"px;top:"+(r.top-3)+"px;width:"+(r.width+6)+"px;height:"+(r.height+6)+"px;pointer-events:none;z-index:2147483647;border:2px solid #0a84ff;border-radius:6px;box-shadow:0 0 0 4px rgba(10,132,255,0.22);transition:opacity 250ms ease;opacity:1;";\
        (document.body||document.documentElement).appendChild(d);\
        setTimeout(function(){d.style.opacity="0";},200);\
        setTimeout(function(){if(d.parentNode)d.parentNode.removeChild(d);},450);}catch(e){}
        """ : ""
        let clearJS = clearInput ? """
        try{if(el.tagName==="INPUT"||el.tagName==="TEXTAREA"||el.isContentEditable){el.focus();\
        if(el.select){el.select();}else{var s=window.getSelection(),g=document.createRange();\
        g.selectNodeContents(el);s.removeAllRanges();s.addRange(g);}}}catch(e){}
        """ : ""
        return """
        (function(){\
        var k=\(jsStringLiteral(key));var m=window.__scopeRefs;\
        var el=(m&&Object.prototype.hasOwnProperty.call(m,k))?m[k]:null;\
        if(!el||!el.isConnected)return JSON.stringify({ok:false,error:"stale ref: run snapshot again"});\
        try{el.scrollIntoView({block:"center",inline:"center",behavior:"instant"});}catch(e){try{el.scrollIntoView();}catch(e2){}}\
        var r=el.getBoundingClientRect();\
        if(r.width<1||r.height<1)return JSON.stringify({ok:false,error:"element not visible"});\
        var dis=!!el.disabled||el.getAttribute("aria-disabled")==="true";\
        \(flashJS)\(clearInput ? "if(!dis){\(clearJS)}" : "")\
        return JSON.stringify({ok:true,x:Math.round(r.left+r.width/2),y:Math.round(r.top+r.height/2),\
        width:Math.round(r.width),height:Math.round(r.height),tag:el.tagName.toLowerCase(),\
        disabled:dis});\
        })()
        """
    }

    /// 任意字串 → JSON 字串字面值（同時是合法的 JS 字串字面值）。
    static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed]),
              let array = String(data: data, encoding: .utf8),
              array.hasPrefix("["), array.hasSuffix("]")
        else { return "\"\"" }
        // JSON 允許 U+2028／U+2029 未跳脫，舊版 JS 不允許：一律跳脫。
        return String(array.dropFirst().dropLast())
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    // MARK: - 解析

    /// 解析快照。根不是物件或沒有 `elements` 陣列 → nil（呼叫者當成 `jsAvailable: false`）。
    ///
    /// 頁面可以改寫 `JSON.stringify`、`String.prototype.slice`，所以所有上限、
    /// ref 格式與「密碼不外洩」在這裡**再執行一次**；不合格的元素直接丟掉。
    public static func parseSnapshot(_ raw: String?) -> ExtractedPageSnapshot? {
        guard let object = jsonObject(raw), let list = object["elements"] as? [Any] else { return nil }
        var elements: [SnapshotElement] = []
        var seen = Set<String>()
        for item in list {
            guard elements.count < maxElements else { break }
            guard let dict = item as? [String: Any],
                  let rawRef = dict["ref"] as? String, let key = normalizeRef(rawRef),
                  !seen.contains(key),
                  let tag = dict["tag"] as? String, !tag.isEmpty
            else { continue }
            seen.insert(key)
            let type = string(dict["type"], max: maxShortFieldLength)
            var value = string(dict["value"], max: maxValueLength)
            if type?.lowercased() == "password", value != nil { value = "" }
            elements.append(SnapshotElement(
                ref: "@" + key,
                tag: String(tag.prefix(maxShortFieldLength)),
                role: string(dict["role"], max: maxShortFieldLength),
                type: type,
                label: string(dict["label"], max: maxLabelLength) ?? "",
                value: value,
                placeholder: string(dict["placeholder"], max: maxLabelLength),
                href: string(dict["href"], max: maxHrefLength),
                disabled: bool(dict["disabled"]) ?? false,
                checked: bool(dict["checked"]),
                x: int(dict["x"]), y: int(dict["y"]),
                width: max(0, int(dict["width"])), height: max(0, int(dict["height"]))))
        }
        let overflow = list.count > elements.count && elements.count >= maxElements
        return ExtractedPageSnapshot(
            viewportWidth: max(0, int(object["viewportWidth"])),
            viewportHeight: max(0, int(object["viewportHeight"])),
            scrollY: max(0, int(object["scrollY"])),
            truncated: (bool(object["truncated"]) ?? false) || overflow,
            elements: elements)
    }

    /// 解析定位結果。任何不對都是 `.failed`（帶給 Agent 看的訊息）。
    public static func parseLocate(_ raw: String?) -> LocateResult {
        guard let raw else { return .failed("page not ready or script timed out") }
        guard let object = jsonObject(raw), let ok = bool(object["ok"]) else {
            return .failed("unexpected response from page")
        }
        guard ok else {
            return .failed(string(object["error"], max: maxErrorLength) ?? "element not found")
        }
        guard let tag = object["tag"] as? String,
              number(object["x"]) != nil, number(object["y"]) != nil
        else { return .failed("unexpected response from page") }
        return .found(LocatedElement(x: int(object["x"]), y: int(object["y"]),
                                     width: max(0, int(object["width"])),
                                     height: max(0, int(object["height"])),
                                     tag: String(tag.prefix(maxShortFieldLength)),
                                     disabled: bool(object["disabled"]) ?? false))
    }

    // MARK: - 小工具

    private static func jsonObject(_ raw: String?) -> [String: Any]? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func string(_ value: Any?, max: Int) -> String? {
        guard let string = value as? String else { return nil }
        return string.count > max ? String(string.prefix(max)) : string
    }

    private static func number(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// 非有限值 → 0；夾在 `Int32` 範圍內（座標可以是負的：元素在視口上方）。
    private static func int(_ value: Any?) -> Int {
        guard let number = number(value) else { return 0 }
        let double = number.doubleValue
        guard double.isFinite else { return 0 }
        return Int(Swift.max(Double(Int32.min), Swift.min(double.rounded(), Double(Int32.max))))
    }
}
