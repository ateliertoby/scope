import Foundation

/// 一個要存下來的分頁；不含執行期狀態（`isLoading`、`find`…）。
public struct SessionTab: Sendable, Equatable {

    public let url: URL
    /// 可能是空字串，恢復時由 `TabModel` 用網址補預設值。
    public let title: String
    /// **整份快照最多一個 true**（見 `sanitized`）。
    public let isActive: Bool

    /// 主 frame 的 `window.scrollY`（CSS px）。0 = 頂部；讀不到時也寫 0，
    /// 與 `HibernatedState.scrollY` 的 `nil`（未知）不同。
    public let scrollY: Double

    public init(url: URL, title: String, isActive: Bool, scrollY: Double = 0) {
        self.url = url
        self.title = title
        self.isActive = isActive
        self.scrollY = scrollY
    }
}

/// 一次會話快照。寫入發生在背景隊列，所以只可以由純值組成。
public struct SessionSnapshot: Sendable, Equatable {

    /// 分頁上限：損壞或惡意的資料庫不可以令 app 開不起來。
    public static let maxTabs = 100

    public var tabs: [SessionTab]
    /// 上一次是不是正常退出。只作記錄，目前**不影響**恢復行為。
    public var cleanExit: Bool
    public var savedAt: Date?

    public init(tabs: [SessionTab] = [], cleanExit: Bool = false, savedAt: Date? = nil) {
        self.tabs = tabs
        self.cleanExit = cleanExit
        self.savedAt = savedAt
    }

    public var isEmpty: Bool { tabs.isEmpty }

    /// 可以寫進資料庫並恢復的網址。白名單：`javascript:`、`data:`、`blob:` 與未知 scheme 一律不存。
    public static func isRestorable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https", "file":
            return true
        case "about":
            // 其他 `about:` 是 Chromium 內部頁，跨版本不保證存在。
            return url.absoluteString == "about:blank"
        default:
            return false
        }
    }

    /// **信任邊界**：磁碟上的內容可能來自舊版本、損壞或被手改過。
    /// 丟掉不可恢復的網址、截斷數量與標題、收斂捲動位置，並確保只有一個 active（第一個贏；沒有就用第一個）。
    public static func sanitized(_ tabs: [SessionTab], limit: Int = maxTabs) -> [SessionTab] {
        guard limit > 0 else { return [] }
        var result: [SessionTab] = []
        for tab in tabs where isRestorable(tab.url) {
            result.append(SessionTab(url: tab.url,
                                     title: String(tab.title.prefix(512)),
                                     isActive: false,
                                     scrollY: sanitizedScroll(tab.scrollY)))
            if result.count >= limit { break }
        }
        guard !result.isEmpty else { return [] }

        let activeIndex = tabs.firstIndex(where: { $0.isActive && isRestorable($0.url) })
            .flatMap { original -> Int? in
                // 換算成過濾之後的索引。
                let before = tabs[..<original].filter { isRestorable($0.url) }.count
                return before < result.count ? before : nil
            } ?? 0

        result[activeIndex] = SessionTab(url: result[activeIndex].url,
                                         title: result[activeIndex].title,
                                         isActive: true,
                                         scrollY: result[activeIndex].scrollY)
        return result
    }

    /// 不合理的值（負數、超出上限、`NaN`／`inf`）歸零而不是夾住，免得捲到一個看似正常的假位置。
    public static func sanitizedScroll(_ value: Double) -> Double {
        guard value.isFinite, value >= 0, value <= ScrollCapture.maxY else { return 0 }
        return value
    }
}

/// 由快照決定啟動時要建哪些分頁、哪一個真的載入。
public enum SessionRestore {

    public struct PlanEntry: Sendable, Equatable {
        public let url: URL
        public let title: String
        public let isActive: Bool
        /// 只有 active 那一個是 `false`。
        public let isHibernated: Bool
        /// 0 = 頂部。active 在載入完成之後套用；休眠的帶進 `HibernatedState`。
        public let scrollY: Double

        public init(url: URL, title: String, isActive: Bool, isHibernated: Bool, scrollY: Double = 0) {
            self.url = url
            self.title = title
            self.isActive = isActive
            self.isHibernated = isHibernated
            self.scrollY = scrollY
        }
    }

    /// 恢復時**只載入 active 分頁**，其餘休眠，避免啟動時同時建立多個 renderer。
    public static func plan(for snapshot: SessionSnapshot,
                            limit: Int = SessionSnapshot.maxTabs) -> [PlanEntry] {
        SessionSnapshot.sanitized(snapshot.tabs, limit: limit).map { tab in
            PlanEntry(url: tab.url,
                      title: tab.title,
                      isActive: tab.isActive,
                      isHibernated: !tab.isActive,
                      scrollY: tab.scrollY)
        }
    }
}
