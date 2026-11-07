import Foundation

/// 系統送進來的網址（`open -a Scope <url>`、雙擊 `.html`、其他 app 的
/// 「用 Scope 開啟」）在這裡排隊，直到主視窗準備好接手。
///
/// 為甚麼需要一個「中途站」而不是 AppDelegate 直接呼叫視窗：
///
/// Apple Event 可以在 `applicationDidFinishLaunching` **之前**就到。那時
/// `BrowserWindowController` 還不存在，沒有東西可以接。若順手把它丟掉，
/// 使用者見到的就是「按了下載的連結，Scope 開了，但只開了一個空白頁」——
/// 而這種 bug 在 log 裡完全看不到痕跡。
///
/// 所以：先排隊，視窗建好之後 `attach` 一次把積壓的交出去。冷啟動與暖啟動
/// 走的是同一條路，只有「排了多久」不同。
@MainActor
final class OpenURLRouter {

    static let shared = OpenURLRouter()

    /// 視窗出現之前最多積壓幾個。20 個已經遠超實際（Finder 一次開 20 個
    /// 檔案），再多的話是有人在灌我們，不是使用者在做事。
    private static let maxPending = 20

    private(set) var pending: [URL] = []

    /// 收到過幾次「系統送來網址」。診斷用：證明網址真的經這條路進來，
    /// 而不是測試自己從側門塞給視窗。
    private(set) var deliveryCount = 0

    /// 因為視窗還沒準備好而先排隊的次數。冷啟動那一次應該 ≥ 1。
    private(set) var queuedCount = 0

    /// 由系統送來的次數（`application(_:open:)`）。
    ///
    /// 為甚麼要跟 `deliveryCount` 分開：模擬測試是直接呼叫 `deliver`，走不到
    /// AppKit 那一段。只有分開計，才可以斷言「這一個分頁是系統真的送進來的」
    /// —— 否則一個壞掉的委派方法會被「測試自己塞」完全遮住。
    private(set) var systemDeliveryCount = 0

    private var sink: (([URL]) -> Void)?

    private init() {}

    /// 系統送來（`application(_:open:)`）。
    func deliverFromSystem(_ urls: [URL]) {
        systemDeliveryCount += 1
        deliver(urls)
    }

    /// 接收一批網址。已經有人接手就立即轉交，否則排隊。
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

    /// 視窗接手。回傳在它出現之前已經收到的網址（冷啟動的那一批）。
    ///
    /// 只保留一個 sink：這是單視窗瀏覽器，第二個視窗不應該偷偷搶走
    /// 「系統開啟網址」的處理權。
    func attach(_ sink: @escaping ([URL]) -> Void) -> [URL] {
        self.sink = sink
        let queued = pending
        pending = []
        return queued
    }

    /// 診斷用：把計數歸零（模擬測試之前呼叫）。
    func resetCountersForDiagnostics() {
        deliveryCount = 0
        queuedCount = 0
        systemDeliveryCount = 0
    }
}
