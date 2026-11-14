import Foundation

/// 一次休眠留下的全部狀態。
///
/// **為甚麼住在 Content 而不是 Browser**：用到它的是「沒有引擎的 surface」
/// （`SnapshotSurface`／`HibernatedSurface`），而依賴方向是 Browser → Content。
/// 放在 Browser 就會令 Content 反過來要 import Browser（目前做不到，也不應該做）。
/// 它是值型別、零依賴，放這一層沒有任何代價。
///
/// **全部是 `let`**：休眠狀態一旦寫下就不應該被改。要更新（例如補上 snapshot
/// 檔名）就換一個新的值 —— 這樣「tab 上的狀態」與「畫面上的東西」永遠是同一個
/// 版本，不會出現「面板說有圖、畫面說冇圖」。
public struct HibernatedState: Sendable, Equatable {

    public let url: URL
    public let title: String

    /// 主 frame 的 `window.scrollY`（CSS px）。
    ///
    /// **取不到時是 nil，不是 0**。「回到頂部」與「不知道原本在哪」是兩件事，
    /// 而 0 會把後者冒充成前者（C4 才會真的去讀它；C3 一律 nil）。
    public let scrollY: Double?

    /// snapshot 檔名（**不是絕對路徑**：Application Support 的位置可以變，
    /// 而路徑一旦寫死，換一個使用者帳號就會指向不存在的東西）。
    ///
    /// nil 代表「這一次沒有圖」—— 那是合法狀態（D2），不是失敗。
    public let snapshotName: String?

    public let hibernatedAt: Date

    /// 為甚麼休眠（給 log 與面板 tooltip）。例如 `"背景 15.2 分鐘"`。
    public let reason: String

    public init(url: URL,
                title: String,
                scrollY: Double? = nil,
                snapshotName: String? = nil,
                hibernatedAt: Date,
                reason: String) {
        self.url = url
        self.title = title
        self.scrollY = scrollY
        self.snapshotName = snapshotName
        self.hibernatedAt = hibernatedAt
        self.reason = reason
    }

    /// 換一個 snapshot 檔名（寫檔是非同步的，狀態可能在寫完之前就建立了）。
    public func withSnapshot(_ name: String?) -> HibernatedState {
        HibernatedState(url: url, title: title, scrollY: scrollY,
                        snapshotName: name, hibernatedAt: hibernatedAt, reason: reason)
    }

    public func age(now: Date) -> TimeInterval {
        now.timeIntervalSince(hibernatedAt)
    }
}
