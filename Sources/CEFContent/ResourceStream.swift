import CEFKit
import Foundation

/// 一條從引擎排空出來的網路事件（M2 C2）。
///
/// 為什麼要有這一層而不是直接給 `Browser.ResourceEvent`：`CEFContent` 不依賴
/// `Browser`（引擎實作不應該認識 tab 邏輯）。由殼層做一次 8 行的轉換，換來的
/// 是依賴方向不會反過來 —— 與 C1 的 `SampledProcess` 同一個理由。
public struct SampledResource: Sendable, Equatable {
    /// 引擎端的單調序號。排空時若有跳號，代表有事件被丟掉（環滿）。
    public let sequence: Int64
    public let browserID: Int
    /// CEF 的 `cef_resource_type_t` 原值。**故意不在這裡映射成列舉** ——
    /// 映射屬於純邏輯，放在 `Browser` 才可以被單元測試鎖住。
    public let rawType: Int32
    public let url: String
    public let firstParty: String
    /// 實際收到的 body bytes。負值代表「不知道」，不是 0。
    public let transferBytes: Int64
    public let durationMS: Double
    /// 由開始載入到收到回應標頭。nil = 沒有收到標頭（快取命中、連線失敗）。
    public let ttfbMS: Double?
    public let httpStatus: Int
    public let urlTruncated: Bool
}

/// 把引擎的固定環排空成值陣列。
///
/// 三條約定：
/// 1. **排空是消費性的。** 取走之後環裡就沒有了，所以只能有一個消費者
///    （現在是診斷，C3 之後是 `NetworkMonitor`）。兩個消費者會互相偷事件，
///    而症狀是「數字偶爾少一半」，很難查。
/// 2. **一次取不完就繼續取。** 環容量 2048，單次 `max` 也是 2048，正常情況
///    一次就取完；但積了兩秒以上就要 loop，否則事件會留在環裡被下一輪擠掉。
/// 3. **不解釋數字。** `transferBytes` 負值、`urlTruncated` 都原樣傳出去，
///    由上面那層決定怎樣顯示。
public enum ResourceStream {

    /// 一次排空的上限。與 `ScopeResourceRingCapacity()` 相同。
    public static var drainCapacity: Int { Int(ScopeResourceRingCapacity()) }

    /// 取走所有待處理的事件（最多 `max` 條）。
    public static func drain(max: Int = 2048) -> [SampledResource] {
        let limit = max > 0 ? max : 2048
        var result: [SampledResource] = []
        while true {
            let count = Int(ScopeResourceDrain(Int32(limit)))
            if count <= 0 {
                break
            }
            result.reserveCapacity(result.count + count)
            for index in 0..<count {
                let i = Int32(index)
                let flags = ScopeResourceFlagsAt(i)
                result.append(SampledResource(
                    sequence: ScopeResourceSequenceAt(i),
                    browserID: Int(ScopeResourceBrowserAt(i)),
                    rawType: ScopeResourceTypeAt(i),
                    url: String(cString: ScopeResourceURLAt(i)),
                    firstParty: String(cString: ScopeResourceFirstPartyAt(i)),
                    transferBytes: ScopeResourceBytesAt(i),
                    durationMS: ScopeResourceDurationMsAt(i),
                    ttfbMS: {
                        let value = ScopeResourceTTFBMsAt(i)
                        return value < 0 ? nil : value
                    }(),
                    httpStatus: Int(ScopeResourceStatusAt(i)),
                    urlTruncated: (flags & Int32(ScopeResourceFlagURLTruncated)) != 0
                ))
            }
            if count < limit {
                break
            }
        }
        return result
    }

    /// 因為環滿而被丟棄的事件數。不是 0 就代表排行可能不完整。
    public static var droppedEvents: Int { Int(ScopeResourceDroppedCount()) }

    /// 已開始載入的請求數。
    public static var startedRequests: Int { Int(ScopeResourceStartedCount()) }

    /// 已完成的請求數（不含取消）。
    public static var completedRequests: Int { Int(ScopeResourceCompletedCount()) }

    /// 被取消的請求數（導航打斷、`window.stop()`）。
    public static var cancelledRequests: Int { Int(ScopeResourceCancelledCount()) }

    /// 清空環與計數器。診斷開始前呼叫，避免上一輪殘留令斷言假性通過。
    public static func reset() {
        ScopeResourceReset()
    }
}
