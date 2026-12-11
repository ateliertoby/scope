import CEFKit
import Foundation

/// 一條從引擎排空出來的網路事件。`CEFContent` 不依賴 `Browser`，由殼層轉換成 `Browser.ResourceEvent`。
public struct SampledResource: Sendable, Equatable {
    /// 引擎端的單調序號。有跳號代表有事件被丟掉（環滿）。
    public let sequence: Int64
    public let browserID: Int
    /// CEF 的 `cef_resource_type_t` 原值，映射在 `Browser`。
    public let rawType: Int32
    public let url: String
    public let firstParty: String
    /// 實際收到的 body bytes。負值代表未知，不是 0。
    public let transferBytes: Int64
    public let durationMS: Double
    /// 由開始載入到收到回應標頭。nil = 沒有收到標頭（快取命中、連線失敗）。
    public let ttfbMS: Double?
    public let httpStatus: Int
    public let urlTruncated: Bool
}

/// 把引擎的固定環排空成值陣列。排空是消費性的，所以只能有一個消費者，否則會互相偷事件。
public enum ResourceStream {

    /// 與 `ScopeResourceRingCapacity()` 相同。
    public static var drainCapacity: Int { Int(ScopeResourceRingCapacity()) }

    /// 取走所有待處理的事件，每批最多 `max` 條。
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

    public static var startedRequests: Int { Int(ScopeResourceStartedCount()) }

    /// 不含取消。
    public static var completedRequests: Int { Int(ScopeResourceCompletedCount()) }

    /// 導航打斷、`window.stop()` 等。
    public static var cancelledRequests: Int { Int(ScopeResourceCancelledCount()) }

    /// 診斷開始前呼叫，避免上一輪殘留令斷言假性通過。
    public static func reset() {
        ScopeResourceReset()
    }
}
