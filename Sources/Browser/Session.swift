import Foundation

/// 一個要存下來的分頁。
///
/// 刻意**不**含 `isLoading`、`find`、`downloads` 這些「執行期狀態」：
/// 存下來的是「下次開機要重建甚麼」，不是「現在畫面長怎樣」。
/// 多存一個 `isLoading = true` 只會令人以為恢復之後會繼續載入。
public struct SessionTab: Sendable, Equatable {

    public let url: URL
    /// 顯示用的標題。可能是空字串（還沒載入完成就退出了），
    /// 恢復時由 `TabModel` 用網址補一個預設值。
    public let title: String
    /// 是不是當時的 active 分頁。**整份快照最多一個 true**（見 `sanitized`）。
    public let isActive: Bool

    public init(url: URL, title: String, isActive: Bool) {
        self.url = url
        self.title = title
        self.isActive = isActive
    }
}

/// 一次會話快照。
///
/// 這是**存進 SQLite 的東西**，所以它必須是 `Sendable` 而且完全由純值組成：
/// 寫入發生在背景隊列，若這裡夾帶任何 AppKit 物件，隔離檢查會在編譯期攔下來
/// （那是好事 —— 它防止了「在背景讀 UI 狀態」這種遲早會 crash 的設計）。
public struct SessionSnapshot: Sendable, Equatable {

    /// 上限。不是為了美觀：一個損壞或惡意的資料庫可以塞十萬行，而啟動時
    /// 一次建十萬個分頁會令 app 看起來「開不起來」。超過就只取前面這些。
    public static let maxTabs = 100

    public var tabs: [SessionTab]
    /// 上一次是不是正常退出（⌘Q）。crash 之後會是 `false`。
    ///
    /// 現在**不用來改變恢復行為**（兩種情況都恢復全部分頁），但它是
    /// 日後「上次沒有正常結束，要恢復嗎？」提示的唯一依據，所以現在就存。
    /// 存了而不用的欄位要說清楚，否則下一個人會以為它已經有效。
    public var cleanExit: Bool
    public var savedAt: Date?

    public init(tabs: [SessionTab] = [], cleanExit: Bool = false, savedAt: Date? = nil) {
        self.tabs = tabs
        self.cleanExit = cleanExit
        self.savedAt = savedAt
    }

    public var isEmpty: Bool { tabs.isEmpty }

    /// 這個網址下次開得回來嗎。
    ///
    /// 白名單而不是黑名單：`javascript:`、`data:`（可以是幾 MB）、`blob:`
    /// （只存在於上一個進程的記憶體）都不該進資料庫。用黑名單的話，
    /// 每一個新 scheme 都是預設放行 —— 而「預設放行」在這裡等於
    /// 「把不該存的東西寫進磁碟」。
    public static func isRestorable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https", "file":
            return true
        case "about":
            // 只有 about:blank 是我們自己會用的；其他 about: 頁面是
            // Chromium 內部的，跨版本不保證存在。
            return url.absoluteString == "about:blank"
        default:
            return false
        }
    }

    /// 把「從磁碟讀回來的東西」整理成可以直接用的清單。
    ///
    /// 這一步是**信任邊界**：資料庫的內容可能來自舊版本、被截斷、或者
    /// 被手改過。恢復時不解釋、不嘗試修復，只做四件事：
    /// 1. 丟掉恢復不回來的網址
    /// 2. 截斷到上限
    /// 3. 確保只有一個 active（多個 → 第一個贏；沒有 → 第一個）
    /// 4. 標題截斷到合理長度（一個百萬字的標題會令每一次重畫都變慢）
    public static func sanitized(_ tabs: [SessionTab], limit: Int = maxTabs) -> [SessionTab] {
        guard limit > 0 else { return [] }
        var result: [SessionTab] = []
        for tab in tabs where isRestorable(tab.url) {
            result.append(SessionTab(url: tab.url,
                                     title: String(tab.title.prefix(512)),
                                     isActive: false))
            if result.count >= limit { break }
        }
        guard !result.isEmpty else { return [] }

        let activeIndex = tabs.firstIndex(where: { $0.isActive && isRestorable($0.url) })
            .flatMap { original -> Int? in
                // 原索引要換算成「過濾之後」的索引：前面若被丟掉幾筆，
                // 直接沿用原索引就會指向錯的分頁。
                let before = tabs[..<original].filter { isRestorable($0.url) }.count
                return before < result.count ? before : nil
            } ?? 0

        result[activeIndex] = SessionTab(url: result[activeIndex].url,
                                         title: result[activeIndex].title,
                                         isActive: true)
        return result
    }
}

/// 由磁碟上的快照決定「啟動時要建哪些分頁、哪一個真的載入」。
///
/// 放在 `Browser` 而不是 `Shell`：這是純決策（輸入快照、輸出一張清單），
/// 可以完全脫離 AppKit 驗證。真正建 surface 的那一步才留在殼層。
public enum SessionRestore {

    public struct PlanEntry: Sendable, Equatable {
        public let url: URL
        public let title: String
        public let isActive: Bool
        /// 只有 active 那一個是 `false` —— 其餘休眠。
        public let isHibernated: Bool
    }

    /// SPEC §8.2：恢復時**只載入 active tab**，其餘 hibernated。
    ///
    /// 理由不是省資源（雖然也省），而是不要令「開機後的觀測資料」失真：
    /// 五個分頁同時載入的話，G3 量到的 CPU／記憶體曲線是「開機風暴」，
    /// 而不是使用者實際會遇到的穩態。
    public static func plan(for snapshot: SessionSnapshot,
                            limit: Int = SessionSnapshot.maxTabs) -> [PlanEntry] {
        SessionSnapshot.sanitized(snapshot.tabs, limit: limit).map { tab in
            PlanEntry(url: tab.url,
                      title: tab.title,
                      isActive: tab.isActive,
                      isHibernated: !tab.isActive)
        }
    }
}
