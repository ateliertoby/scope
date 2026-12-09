import Foundation

// M7 M2：元素版面診斷（`GET /tabs/:id/inspect?ref=@e3` 或 `?selector=.card`）。
//
// 與 `PageSnapshotScript` 同一個原則：JS 是**資料**，與它的回程解析放在一起。
// 唯一被參數化的是 ref（經 `PageSnapshotScript.normalizeRef` 嚴格驗證）或 CSS selector
// （以 JSON 字串字面值嵌入，交給 `document.querySelector`，壞 selector 只會被 catch）。
// **唯讀**：不捲動、不聚焦、不改 DOM —— 人類正在看的分頁也可以安全地查。

/// 要查的元素：快照的 `@eN`，或 CSS selector。
public enum BridgeInspectTarget: Sendable, Equatable {
    case ref(String)
    case selector(String)

    public static let maxSelectorLength = 512

    /// `?ref=@e3` 或 `?selector=.card`（擇一）。都沒有、兩個都有、格式不對 → 400。
    public static func parse(_ query: [String: String]) throws -> BridgeInspectTarget {
        let ref = query["ref"].map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let selector = query["selector"].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        switch (ref.isEmpty, selector.isEmpty) {
        case (true, true):
            throw BridgeBodyError.malformed("ref or selector is required (e.g. ?ref=@e3 or ?selector=.card)")
        case (false, false):
            throw BridgeBodyError.malformed("give either ref or selector, not both")
        case (false, true):
            guard let key = PageSnapshotScript.normalizeRef(ref) else {
                throw BridgeBodyError.malformed("ref must look like @e3")
            }
            return .ref("@" + key)
        case (true, false):
            guard selector.count <= maxSelectorLength else {
                throw BridgeBodyError.malformed("selector must be at most \(maxSelectorLength) characters")
            }
            return .selector(selector)
        }
    }

    /// 給人看的描述（回應裡的 `target`）。
    public var description: String {
        switch self {
        case .ref(let ref): return ref
        case .selector(let selector): return selector
        }
    }
}

/// 視口座標（CSS px，一位小數）。
public struct InspectRect: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// 四邊（CSS px）。
public struct InspectEdges: Codable, Sendable, Equatable {
    public let top: Double
    public let right: Double
    public let bottom: Double
    public let left: Double

    public init(top: Double, right: Double, bottom: Double, left: Double) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    /// CSS 簡寫：`"0px"`、`"8px 16px"`、`"1px 2px 3px"`、`"1px 2px 3px 4px"`。
    public var shorthand: String {
        func px(_ v: Double) -> String {
            (v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)) + "px"
        }
        if top == bottom && left == right {
            return top == left ? px(top) : "\(px(top)) \(px(right))"
        }
        if left == right { return "\(px(top)) \(px(right)) \(px(bottom))" }
        return "\(px(top)) \(px(right)) \(px(bottom)) \(px(left))"
    }
}

public struct InspectBoxModel: Codable, Sendable, Equatable {
    public let margin: InspectEdges
    public let padding: InspectEdges
    public let border: InspectEdges

    public init(margin: InspectEdges, padding: InspectEdges, border: InspectEdges) {
        self.margin = margin
        self.padding = padding
        self.border = border
    }
}

/// 頁面回傳的元素診斷。`found == false` 時只有 `error` 有意義。
public struct PageInspectPayload: Codable, Equatable, Sendable {
    public let found: Bool
    /// 找不到的原因：stale ref、selector 不合法、沒有元素符合、頁面未就緒。
    public let error: String?
    public let tag: String
    public let id: String?
    public let classes: [String]
    public let role: String?
    /// 可見文字（空白合併、上限 160 字）。
    public let text: String
    /// 最近的 `data-src`（`file:line:col`，UI pin 的原始碼對應）。
    public let dataSrc: String?
    public let rect: InspectRect?
    public let boxModel: InspectBoxModel?
    /// 關鍵 computed styles（key 是 `PageInspectScript.styleKeys`）。
    public let styles: [String: String]
    /// 由近到遠最多 6 個祖先：`div#app.main [flex, relative, overflow:hidden]`。
    public let parents: [String]
    public let visible: Bool
    public let inViewport: Bool
    /// 元素中心點被別的元素蓋住：`div#modal.overlay (position:fixed, z-index:1000)`。
    public let coveredBy: String?

    public init(found: Bool, error: String? = nil, tag: String = "", id: String? = nil, classes: [String] = [],
                role: String? = nil, text: String = "", dataSrc: String? = nil, rect: InspectRect? = nil,
                boxModel: InspectBoxModel? = nil, styles: [String: String] = [:], parents: [String] = [],
                visible: Bool = false, inViewport: Bool = false, coveredBy: String? = nil) {
        self.found = found
        self.error = error
        self.tag = tag
        self.id = id
        self.classes = classes
        self.role = role
        self.text = text
        self.dataSrc = dataSrc
        self.rect = rect
        self.boxModel = boxModel
        self.styles = styles
        self.parents = parents
        self.visible = visible
        self.inViewport = inViewport
        self.coveredBy = coveredBy
    }

    public static func failure(_ message: String) -> PageInspectPayload {
        PageInspectPayload(found: false, error: message)
    }
}

/// `GET …/inspect` 的回應：分頁中繼資料 + 元素診斷（攤平在同一層）。
public struct BridgeInspectPayload: Codable, Equatable, Sendable {
    public let tabId: String
    public let url: String
    /// `@e3` 或 selector 原文。
    public let target: String
    public let element: PageInspectPayload

    public init(tabID: UUID, url: String, target: BridgeInspectTarget, element: PageInspectPayload) {
        self.tabId = tabID.uuidString
        self.url = url
        self.target = target.description
        self.element = element
    }

    private enum CodingKeys: String, CodingKey { case tabId, url, target }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tabId, forKey: .tabId)
        try container.encode(url, forKey: .url)
        try container.encode(target, forKey: .target)
        try element.encode(to: encoder)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tabId = try container.decode(String.self, forKey: .tabId)
        url = try container.decode(String.self, forKey: .url)
        target = try container.decode(String.self, forKey: .target)
        element = try PageInspectPayload(from: decoder)
    }
}

public enum PageInspectScript {

    public static let maxTextLength = 160
    public static let maxParents = 6
    static let maxClasses = 20
    static let maxShortFieldLength = 64
    static let maxDescriptorLength = 200
    static let maxStyleValueLength = 160

    /// 回傳的 computed styles（CSSStyleDeclaration 的 camelCase 名稱）。
    public static let styleKeys = [
        "display", "position", "visibility", "opacity", "zIndex", "overflow", "overflowX", "overflowY",
        "pointerEvents", "boxSizing", "flexDirection", "justifyContent", "alignItems", "gridTemplateColumns",
        "color", "backgroundColor", "fontFamily", "fontSize", "fontWeight", "lineHeight",
    ]

    /// 一個**表達式**（IIFE），回傳 JSON 字串。
    public static func expression(for target: BridgeInspectTarget) -> String? {
        let lookup: String
        switch target {
        case .ref(let raw):
            guard let key = PageSnapshotScript.normalizeRef(raw) else { return nil }
            lookup = """
            var k=\(PageSnapshotScript.jsStringLiteral(key));var m=window.__scopeRefs;\
            var el=(m&&Object.prototype.hasOwnProperty.call(m,k))?m[k]:null;\
            if(!el||!el.isConnected)return fail("stale ref: run snapshot again");
            """
        case .selector(let selector):
            guard !selector.isEmpty, selector.count <= BridgeInspectTarget.maxSelectorLength else { return nil }
            lookup = """
            var el;try{el=document.querySelector(\(PageSnapshotScript.jsStringLiteral(selector)));}\
            catch(e){return fail("invalid selector: "+String(e&&e.message||e).slice(0,160));}\
            if(!el)return fail("no element matches selector");
            """
        }
        let styles = styleKeys.map { "\($0):1" }.joined(separator: ",")
        return """
        (function(){\
        function fail(msg){return JSON.stringify({found:false,error:msg});}\
        function r1(v){v=Number(v);return isFinite(v)?Math.round(v*10)/10:0;}\
        function px(v){return r1(parseFloat(v)||0);}\
        function desc(e){if(!e||!e.tagName)return "";var s=e.tagName.toLowerCase();\
        if(e.id)s+="#"+String(e.id).slice(0,40);\
        var c=e.getAttribute&&e.getAttribute("class");\
        if(c){c=String(c).trim().split(/\\s+/).filter(Boolean).slice(0,3).map(function(x){return x.slice(0,30);});\
        if(c.length)s+="."+c.join(".");}return s;}\
        function hints(cs){var h=[];if(!cs)return h;var d=cs.display;\
        if(d==="flex"||d==="inline-flex")h.push(cs.flexDirection&&cs.flexDirection.indexOf("column")===0?"flex-col":"flex");\
        else if(d==="grid"||d==="inline-grid")h.push("grid");else if(d==="none")h.push("display:none");\
        if(cs.position&&cs.position!=="static")h.push(cs.position);\
        if(cs.zIndex&&cs.zIndex!=="auto")h.push("z:"+cs.zIndex);\
        var ox=cs.overflowX,oy=cs.overflowY;\
        if(ox!=="visible"||oy!=="visible")h.push(ox===oy?"overflow:"+ox:"overflow:"+ox+"/"+oy);\
        if(parseFloat(cs.opacity)<1)h.push("opacity:"+cs.opacity);\
        if(cs.transform&&cs.transform!=="none")h.push("transform");\
        if(cs.visibility&&cs.visibility!=="visible")h.push("visibility:"+cs.visibility);return h;}\
        \(lookup)\
        var cs=window.getComputedStyle(el);var r=el.getBoundingClientRect();\
        var iw=window.innerWidth||0,ih=window.innerHeight||0;\
        var vis=r.width>0&&r.height>0&&!!cs&&cs.display!=="none"&&cs.visibility==="visible"&&parseFloat(cs.opacity)>0;\
        try{if(vis&&el.checkVisibility)vis=el.checkVisibility({opacityProperty:true,visibilityProperty:true});}catch(e){}\
        var inv=r.bottom>0&&r.right>0&&r.top<ih&&r.left<iw;\
        var covered=null;\
        if(vis&&inv){var cx=(Math.max(r.left,0)+Math.min(r.right,iw))/2,cy=(Math.max(r.top,0)+Math.min(r.bottom,ih))/2;\
        var hit=document.elementFromPoint(cx,cy);\
        var ok=!hit||hit===el||el.contains(hit)||(hit.tagName==="LABEL"&&(hit.contains(el)||(el.labels&&Array.prototype.indexOf.call(el.labels,hit)>=0)));\
        if(!ok){var hs=window.getComputedStyle(hit);var extra=[];\
        if(hs){if(hs.position!=="static")extra.push("position:"+hs.position);if(hs.zIndex!=="auto")extra.push("z-index:"+hs.zIndex);\
        if(hit.contains(el))extra.push("ancestor; target may have pointer-events:none");}\
        covered=desc(hit)+(extra.length?" ("+extra.join(", ")+")":"");}}\
        var st={};var keys={\(styles)};for(var key in keys){try{var v=cs[key];if(v!=null&&v!=="")st[key]=String(v).slice(0,\(maxStyleValueLength));}catch(e){}}\
        function edges(p,s){return{top:px(cs[p+"Top"+s]),right:px(cs[p+"Right"+s]),bottom:px(cs[p+"Bottom"+s]),left:px(cs[p+"Left"+s])};}\
        var parents=[];var p=el.parentElement;\
        while(p&&parents.length<\(maxParents)&&p!==document.documentElement){\
        var h=hints(window.getComputedStyle(p));parents.push(desc(p)+(h.length?" ["+h.join(", ")+"]":""));p=p.parentElement;}\
        var c=el.getAttribute("class");var src=el.closest?el.closest("[data-src]"):null;\
        var tx=(el.innerText||el.textContent||"").replace(/\\s+/g," ").trim();\
        return JSON.stringify({found:true,tag:el.tagName.toLowerCase(),id:el.id||null,\
        classes:c?String(c).trim().split(/\\s+/).filter(Boolean).slice(0,\(maxClasses)):[],\
        role:el.getAttribute("role")||null,text:tx.slice(0,\(maxTextLength)),\
        dataSrc:src?src.getAttribute("data-src"):null,\
        rect:{x:r1(r.left),y:r1(r.top),width:r1(r.width),height:r1(r.height)},\
        boxModel:{margin:edges("margin",""),padding:edges("padding",""),border:edges("border","Width")},\
        styles:st,parents:parents,visible:vis,inViewport:inv,coveredBy:covered});\
        })()
        """
    }

    // MARK: - 解析

    /// 解析頁面回應。所有上限在這裡**再執行一次**（頁面可以改寫 `JSON.stringify`）。
    public static func parse(_ raw: String?) -> PageInspectPayload {
        guard let raw else { return .failure("page not ready or script timed out (tab hibernated or loading?)") }
        guard let object = PageScriptJSON.object(raw), let found = PageScriptJSON.bool(object["found"]) else {
            return .failure("unexpected response from page")
        }
        guard found else {
            return .failure(PageScriptJSON.string(object["error"], max: maxDescriptorLength) ?? "element not found")
        }
        guard let tag = PageScriptJSON.string(object["tag"], max: maxShortFieldLength), !tag.isEmpty else {
            return .failure("unexpected response from page")
        }
        var styles: [String: String] = [:]
        if let raw = object["styles"] as? [String: Any] {
            for key in styleKeys {
                if let value = PageScriptJSON.string(raw[key], max: maxStyleValueLength) { styles[key] = value }
            }
        }
        let classes = (object["classes"] as? [Any] ?? []).prefix(maxClasses)
            .compactMap { PageScriptJSON.string($0, max: maxShortFieldLength) }
        let parents = (object["parents"] as? [Any] ?? []).prefix(maxParents)
            .compactMap { PageScriptJSON.string($0, max: maxDescriptorLength) }
        return PageInspectPayload(
            found: true,
            tag: tag,
            id: PageScriptJSON.string(object["id"], max: maxShortFieldLength),
            classes: classes,
            role: PageScriptJSON.string(object["role"], max: maxShortFieldLength),
            text: PageScriptJSON.string(object["text"], max: maxTextLength) ?? "",
            dataSrc: PageScriptJSON.string(object["dataSrc"], max: maxDescriptorLength),
            rect: rect(object["rect"]),
            boxModel: boxModel(object["boxModel"]),
            styles: styles,
            parents: parents,
            visible: PageScriptJSON.bool(object["visible"]) ?? false,
            inViewport: PageScriptJSON.bool(object["inViewport"]) ?? false,
            coveredBy: PageScriptJSON.string(object["coveredBy"], max: maxDescriptorLength))
    }

    private static func rect(_ value: Any?) -> InspectRect? {
        guard let dict = value as? [String: Any] else { return nil }
        return InspectRect(x: PageScriptJSON.double(dict["x"]) ?? 0, y: PageScriptJSON.double(dict["y"]) ?? 0,
                           width: max(0, PageScriptJSON.double(dict["width"]) ?? 0),
                           height: max(0, PageScriptJSON.double(dict["height"]) ?? 0))
    }

    private static func boxModel(_ value: Any?) -> InspectBoxModel? {
        guard let dict = value as? [String: Any] else { return nil }
        func edges(_ key: String) -> InspectEdges {
            let e = dict[key] as? [String: Any] ?? [:]
            return InspectEdges(top: PageScriptJSON.double(e["top"]) ?? 0, right: PageScriptJSON.double(e["right"]) ?? 0,
                                bottom: PageScriptJSON.double(e["bottom"]) ?? 0, left: PageScriptJSON.double(e["left"]) ?? 0)
        }
        return InspectBoxModel(margin: edges("margin"), padding: edges("padding"), border: edges("border"))
    }
}

// MARK: - 共用的 JSON 小工具（inspect／audit／storage）

/// 頁面回傳的 JSON 一律當成不可信輸入：型別要對、數字要有限、字串要夾長度。
enum PageScriptJSON {

    static func object(_ raw: String?) -> [String: Any]? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func string(_ value: Any?, max: Int) -> String? {
        guard let string = value as? String else { return nil }
        return string.count > max ? String(string.prefix(max)) : string
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// 有限數字（一位小數）；其他一律 nil。
    static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite else { return nil }
        return (Swift.max(-1e12, Swift.min(double, 1e12)) * 10).rounded() / 10
    }

    /// 非負整數（夾在 `Int32.max`）；其他一律 0。
    static func count(_ value: Any?) -> Int {
        guard let double = double(value) else { return 0 }
        return Int(Swift.max(0, Swift.min(double.rounded(), Double(Int32.max))))
    }
}
