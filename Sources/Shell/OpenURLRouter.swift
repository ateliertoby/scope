import Foundation

/// 系統送來的網址的中途站。它們可能在主視窗存在**之前**就到，所以先排隊，`attach` 時一次交出。
@MainActor
final class OpenURLRouter {

    static let shared = OpenURLRouter()

    /// 視窗出現之前最多積壓幾個。
    private static let maxPending = 20

    private(set) var pending: [URL] = []

    /// 診斷用：收到過幾次（包括測試直接呼叫 `deliver`）。
    private(set) var deliveryCount = 0

    /// 因為視窗還沒準備好而先排隊的次數。
    private(set) var queuedCount = 0

    /// 只計經 `application(_:open:)` 來的，與測試直接呼叫 `deliver` 分開。
    private(set) var systemDeliveryCount = 0

    private var sink: (([URL]) -> Void)?

    private init() {}

    func deliverFromSystem(_ urls: [URL]) {
        systemDeliveryCount += 1
        deliver(urls)
    }

    /// 已經有人接手就立即轉交，否則排隊。
    func deliver(_ urls: [URL]) {
        let usable = urls.filter { $0.scheme != nil }
        guard !usable.isEmpty else { return }
        deliveryCount += 1

        if let sink {
            sink(usable)
            return
        }

        queuedCount += 1
        let room = Self.maxPending - pending.count
        if room <= 0 {
            NSLog("[scope] 開啟網址的請求積壓超過 %d 個，丟棄其餘", Self.maxPending)
            return
        }
        pending.append(contentsOf: usable.prefix(room))
    }

    /// 視窗接手，回傳之前積壓的網址。只保留一個 sink（primary 視窗）。
    func attach(_ sink: @escaping ([URL]) -> Void) -> [URL] {
        self.sink = sink
        let queued = pending
        pending = []
        return queued
    }

    func resetCountersForDiagnostics() {
        deliveryCount = 0
        queuedCount = 0
        systemDeliveryCount = 0
    }
}
