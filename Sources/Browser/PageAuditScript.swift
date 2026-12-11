import Foundation

// M7 M2：一鍵網站體檢（`GET /tabs/:id/audit`）。
//
// 一次 `evaluateJavaScript` 收集 Performance API（DCL／load／FCP／LCP／CLS／Long Tasks）與
// DOM 健康度（節點數、橫向溢出與元兇、壞圖、缺 alt、無標記按鈕）。Scope 自己的分頁
// CPU／RSS／流量與錯誤計數由殼層合併（`AgentContextProvider+DevTools`）。唯讀，不改頁面。

/// Performance API 的時間（ms，相對 navigation start）。拿不到的是 `nil`。
public struct AuditVitals: Codable, Sendable, Equatable {
    public let domContentLoadedMS: Double?
    public let loadMS: Double?
    public let fcpMS: Double?
    public let lcpMS: Double?
    public let cls: Double?
    public let longTaskCount: Int
    public let longTaskMaxMS: Double?

    public init(domContentLoadedMS: Double? = nil, loadMS: Double? = nil, fcpMS: Double? = nil,
                lcpMS: Double? = nil, cls: Double? = nil, longTaskCount: Int = 0, longTaskMaxMS: Double? = nil) {
        self.domContentLoadedMS = domContentLoadedMS
        self.loadMS = loadMS
        self.fcpMS = fcpMS
        self.lcpMS = lcpMS
        self.cls = cls
        self.longTaskCount = longTaskCount
        self.longTaskMaxMS = longTaskMaxMS
    }
}

/// DOM 與響應式健康度。
public struct AuditDOM: Codable, Sendable, Equatable {
    public let nodeCount: Int
    public let viewportWidth: Int
    public let viewportHeight: Int
    public let scrollWidth: Int
    public let scrollHeight: Int
    /// `scrollWidth > viewportWidth + 1`（Swift 端重算，不信頁面）。
    public let horizontalOverflow: Bool
    /// 最多 5 個：`div#hero.banner (+120px)`。
    public let overflowingElements: [String]
    /// 最多 10 個（網址已脫敏）。
    public let brokenImages: [String]
    public let missingAltCount: Int
    public let emptyButtonCount: Int
    /// 最多 5 個無標記按鈕的描述（方便 `inspect`）。
    public let emptyButtons: [String]

    public init(nodeCount: Int, viewportWidth: Int, viewportHeight: Int, scrollWidth: Int, scrollHeight: Int,
                overflowingElements: [String] = [], brokenImages: [String] = [], missingAltCount: Int = 0,
                emptyButtonCount: Int = 0, emptyButtons: [String] = []) {
        self.nodeCount = nodeCount
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.scrollWidth = scrollWidth
        self.scrollHeight = scrollHeight
        self.horizontalOverflow = scrollWidth > viewportWidth + 1
        self.overflowingElements = overflowingElements
        self.brokenImages = brokenImages
        self.missingAltCount = missingAltCount
        self.emptyButtonCount = emptyButtonCount
        self.emptyButtons = emptyButtons
    }
}

/// 頁面那一半的體檢結果。
public struct PageAuditResult: Sendable, Equatable {
    public let vitals: AuditVitals
    public let dom: AuditDOM
}

/// Scope 觀測層量到的這個分頁（`ObservationFeed` 最近一次樣本）。
public struct BridgeAuditResources: Codable, Sendable, Equatable {
    /// 單核百分比；樣本未就緒是 `nil`。
    public let cpuPercent: Double?
    /// renderer 的 physical footprint（MB，一位小數）。
    public let rssMB: Double?
    /// renderer 與其他分頁共用（數字是整個程序的）。
    public let sharedProcess: Bool
    /// 自取樣開始累計的傳輸量與請求數。
    public let networkBytes: UInt64?
    public let requestCount: Int?

    public init(cpuPercent: Double?, rssMB: Double?, sharedProcess: Bool = false,
                networkBytes: UInt64?, requestCount: Int?) {
        self.cpuPercent = cpuPercent
        self.rssMB = rssMB
        self.sharedProcess = sharedProcess
        self.networkBytes = networkBytes
        self.requestCount = requestCount
    }

    /// 兩邊都沒有這個分頁的資料 → `nil`（JSON 裡不出現 `resources`）。
    public init?(resource: TabResource?, network: TabNetwork?) {
        guard resource != nil || network != nil else { return nil }
        let cpu = resource?.cpuPercent.map { ($0 * 10).rounded() / 10 }
        let rss = resource?.footprintBytes.map { (Double($0) / 1_048_576 * 10).rounded() / 10 }
        self.init(cpuPercent: cpu, rssMB: rss, sharedProcess: resource?.isShared ?? false,
                  networkBytes: network?.bytes, requestCount: network?.requestCount)
    }
}

/// 目前的錯誤計數（與 `errors` 端點同一份資料）。
public struct BridgeAuditErrors: Codable, Sendable, Equatable {
    public let consoleErrors: Int
    public let consoleWarnings: Int
    public let failedRequests: Int

    public init(consoleErrors: Int, consoleWarnings: Int, failedRequests: Int) {
        self.consoleErrors = consoleErrors
        self.consoleWarnings = consoleWarnings
        self.failedRequests = failedRequests
    }

    public init(_ errors: BridgeErrorsPayload) {
        let errorCount = errors.console.filter { $0.level == "error" }.count
        self.init(consoleErrors: errorCount, consoleWarnings: errors.console.count - errorCount,
                  failedRequests: errors.network.count)
    }
}

/// `GET …/audit` 的回應。頁面讀不到（休眠、逾時）時 `jsAvailable: false`，沒有 `vitals`／`dom`。
public struct BridgeAuditPayload: Codable, Sendable, Equatable {
    public let tabId: String
    public let url: String
    public let title: String
    public let jsAvailable: Bool
    public let vitals: AuditVitals?
    public let dom: AuditDOM?
    public let resources: BridgeAuditResources?
    public let errors: BridgeAuditErrors

    public init(tabID: UUID, url: String, title: String, page: PageAuditResult?,
                resources: BridgeAuditResources?, errors: BridgeAuditErrors) {
        self.tabId = tabID.uuidString
        self.url = url
        self.title = title
        self.jsAvailable = page != nil
        self.vitals = page?.vitals
        self.dom = page?.dom
        self.resources = resources
        self.errors = errors
    }
}

public enum PageAuditScript {

    public static let maxOverflowing = 5
    public static let maxBrokenImages = 10
    public static let maxEmptyButtons = 5
    /// 找溢出元兇時最多看幾個元素（大頁面不要卡住 renderer）。
    static let maxScannedElements = 5_000
    static let maxDescriptorLength = 200
    static let maxImageLength = 200

    /// 一個**表達式**（IIFE），回傳 JSON 字串。
    ///
    /// `timeline` 只給 navigation／paint。LCP／layout-shift／longtask 是 observer-only：對它們呼叫
    /// `getEntriesByType`，Chromium 每次都會在**頁面的** console 留一條
    /// 「Deprecated API for given entry type.」，所以一律走 `observed`
    /// （`PerformanceObserver({buffered:true}).takeRecords()`，同步取回已緩衝的條目）。
    public static let expression: String = """
    (function(){\
    function num(v){v=Number(v);return isFinite(v)&&v>=0?Math.round(v*10)/10:null;}\
    var sup=[];try{sup=PerformanceObserver.supportedEntryTypes||[];}catch(e){}\
    function timeline(t){try{return performance.getEntriesByType(t)||[];}catch(e){return [];}}\
    function observed(t){var out=[];if(sup.indexOf(t)>=0){try{var o=new PerformanceObserver(function(){});\
    o.observe({type:t,buffered:true});out=o.takeRecords()||[];o.disconnect();}catch(e){}}return out;}\
    function desc(e){var s=e.tagName.toLowerCase();if(e.id)s+="#"+String(e.id).slice(0,40);\
    var c=e.getAttribute("class");if(c){c=String(c).trim().split(/\\s+/).filter(Boolean).slice(0,3).map(function(x){return x.slice(0,30);});\
    if(c.length)s+="."+c.join(".");}return s;}\
    var nav=timeline("navigation")[0];\
    var dcl=nav&&nav.domContentLoadedEventEnd>0?num(nav.domContentLoadedEventEnd):null;\
    var load=nav&&nav.loadEventEnd>0?num(nav.loadEventEnd):null;\
    var fcp=null;timeline("paint").forEach(function(p){if(p.name==="first-contentful-paint")fcp=num(p.startTime);});\
    var lcpL=observed("largest-contentful-paint");var lcp=lcpL.length?num(lcpL[lcpL.length-1].startTime):null;\
    var cls=null;if(sup.indexOf("layout-shift")>=0){cls=0;observed("layout-shift").forEach(function(s){if(!s.hadRecentInput)cls+=Number(s.value)||0;});cls=Math.round(cls*10000)/10000;}\
    var lt=observed("longtask");var ltMax=null;lt.forEach(function(t){var d=num(t.duration);if(d!=null&&(ltMax==null||d>ltMax))ltMax=d;});\
    var de=document.documentElement,b=document.body;\
    var vw=Math.round(de.clientWidth||window.innerWidth||0),vh=Math.round(de.clientHeight||window.innerHeight||0);\
    var sw=Math.max(de.scrollWidth||0,b?b.scrollWidth:0),sh=Math.max(de.scrollHeight||0,b?b.scrollHeight:0);\
    var all=document.getElementsByTagName("*");var over=[];var hit=new Set();\
    function clipped(e){for(var p=e.parentElement;p&&p!==de;p=p.parentElement){if(p===b)break;\
    var cs=window.getComputedStyle(p);if(cs.overflowX!=="visible")return true;}return false;}\
    if(sw>vw+1){for(var i=0;i<all.length&&i<\(maxScannedElements)&&over.length<\(maxOverflowing);i++){var e=all[i];\
    if(e===de||e===b)continue;var r=e.getBoundingClientRect();if(r.right<=vw+1)continue;hit.add(e);\
    if(e.parentElement&&hit.has(e.parentElement))continue;\
    var pos=window.getComputedStyle(e).position;if(pos==="fixed"||clipped(e))continue;\
    over.push(desc(e)+" (+"+Math.round(r.right-vw)+"px)");}}\
    var imgs=document.images||[];var broken=[];var noAlt=0;\
    for(var j=0;j<imgs.length;j++){var im=imgs[j];if(!im.hasAttribute("alt"))noAlt++;\
    var src=im.currentSrc||im.getAttribute("src")||"";\
    if(src&&im.complete&&im.naturalWidth===0&&broken.length<\(maxBrokenImages))\
    broken.push({src:src.slice(0,512),alt:(im.getAttribute("alt")||"").slice(0,80)});}\
    var btns=document.querySelectorAll("button,[role=button]");var empty=0;var emptyList=[];\
    for(var k=0;k<btns.length;k++){var bt=btns[k];var br=bt.getBoundingClientRect();if(br.width<1||br.height<1)continue;\
    if((bt.innerText||"").trim())continue;\
    if((bt.getAttribute("aria-label")||"").trim()||(bt.getAttribute("title")||"").trim()||bt.getAttribute("aria-labelledby"))continue;\
    if(bt.querySelector("img[alt]:not([alt='']),svg title,[aria-label]:not([aria-label=''])"))continue;\
    empty++;if(emptyList.length<\(maxEmptyButtons))emptyList.push(desc(bt));}\
    return JSON.stringify({vitals:{domContentLoadedMS:dcl,loadMS:load,fcpMS:fcp,lcpMS:lcp,cls:cls,\
    longTaskCount:lt.length,longTaskMaxMS:ltMax},\
    dom:{nodeCount:all.length,viewportWidth:vw,viewportHeight:vh,scrollWidth:sw,scrollHeight:sh,\
    overflowingElements:over,brokenImages:broken,missingAltCount:noAlt,emptyButtonCount:empty,emptyButtons:emptyList}});\
    })()
    """

    // MARK: - 解析

    /// 根不是物件或缺 `vitals`／`dom` → nil（呼叫者當成 `jsAvailable: false`）。
    public static func parse(_ raw: String?) -> PageAuditResult? {
        guard let object = PageScriptJSON.object(raw),
              let v = object["vitals"] as? [String: Any],
              let d = object["dom"] as? [String: Any]
        else { return nil }
        /// 負的時間不合理（頁面改寫了 Performance API）：當成拿不到。
        func nonNegative(_ value: Any?) -> Double? { PageScriptJSON.double(value).flatMap { $0 >= 0 ? $0 : nil } }
        let vitals = AuditVitals(
            domContentLoadedMS: nonNegative(v["domContentLoadedMS"]),
            loadMS: nonNegative(v["loadMS"]),
            fcpMS: nonNegative(v["fcpMS"]),
            lcpMS: nonNegative(v["lcpMS"]),
            // CLS 是 0.xxxx 的量級：不經 `double` 的一位小數，自己取四位。
            cls: (v["cls"] as? NSNumber).flatMap { n -> Double? in
                guard CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
                return (max(0, min(n.doubleValue, 1e6)) * 10_000).rounded() / 10_000
            },
            longTaskCount: PageScriptJSON.count(v["longTaskCount"]),
            longTaskMaxMS: nonNegative(v["longTaskMaxMS"]))
        let overflowing = (d["overflowingElements"] as? [Any] ?? []).prefix(maxOverflowing)
            .compactMap { PageScriptJSON.string($0, max: maxDescriptorLength) }
        let broken = (d["brokenImages"] as? [Any] ?? []).prefix(maxBrokenImages).compactMap(brokenImage)
        let emptyButtons = (d["emptyButtons"] as? [Any] ?? []).prefix(maxEmptyButtons)
            .compactMap { PageScriptJSON.string($0, max: maxDescriptorLength) }
        let dom = AuditDOM(
            nodeCount: PageScriptJSON.count(d["nodeCount"]),
            viewportWidth: PageScriptJSON.count(d["viewportWidth"]),
            viewportHeight: PageScriptJSON.count(d["viewportHeight"]),
            scrollWidth: PageScriptJSON.count(d["scrollWidth"]),
            scrollHeight: PageScriptJSON.count(d["scrollHeight"]),
            overflowingElements: overflowing,
            brokenImages: broken,
            missingAltCount: PageScriptJSON.count(d["missingAltCount"]),
            emptyButtonCount: PageScriptJSON.count(d["emptyButtonCount"]),
            emptyButtons: emptyButtons)
        return PageAuditResult(vitals: vitals, dom: dom)
    }

    /// `{src, alt}` → 脫敏後的網址（`data:` 只留 MIME），沒有網址就用 `alt="…"`。
    static func brokenImage(_ value: Any?) -> String? {
        guard let dict = value as? [String: Any] else { return nil }
        let src = PageScriptJSON.string(dict["src"], max: 2_048) ?? ""
        let alt = PageScriptJSON.string(dict["alt"], max: 80) ?? ""
        let shown: String
        if src.lowercased().hasPrefix("data:") {
            shown = String(src.prefix(while: { $0 != "," && $0 != ";" }).prefix(60)) + ",…"
        } else if !src.isEmpty {
            shown = DevToolsRedaction.sanitizeURL(src)
        } else if !alt.isEmpty {
            shown = "alt=\"\(alt)\""
        } else {
            return nil
        }
        return String(shown.prefix(maxImageLength))
    }
}
