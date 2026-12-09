import Foundation

/// 頁面的一條 console 警告／錯誤（M4 M2：給外部 Agent 看的「這頁哪裡壞了」）。
///
/// 只收 warning 與 error：`log`／`info` 量大而且幾乎都是噪音，
/// 把它們放進來，50 條的環幾秒就被洗掉，真正的錯誤反而看不到。
public struct ConsoleEntry: Sendable, Equatable, Codable {
    /// `"warning"` 或 `"error"`。
    public let level: String
    public let message: String
    public let source: String
    public let line: Int
    public let timestamp: TimeInterval
    /// M7 M1：CDP 收到的 call stack（最多 8 格）。沒有 CDP 時是 `nil`（JSON 裡不出現，向後相容）。
    public let stack: [String]?

    /// 單條訊息的長度上限。頁面可以 `console.error` 一個幾 MB 的字串，
    /// 50 條 × 幾 MB 就變成由頁面控制的記憶體用量。
    public static let maxMessageLength = 4_000

    public init(level: String, message: String, source: String, line: Int,
                timestamp: TimeInterval = Date().timeIntervalSince1970, stack: [String]? = nil) {
        self.level = level
        self.message = message.count > Self.maxMessageLength
            ? String(message.prefix(Self.maxMessageLength)) + "…"
            : message
        self.source = source.count > Self.maxMessageLength
            ? String(source.prefix(Self.maxMessageLength))
            : source
        self.line = line
        self.timestamp = timestamp
        self.stack = stack
    }
}

/// 一條失敗的網路請求（`httpStatus >= 400` 或 `0` = 沒有回應）。
public struct FailedRequestEntry: Sendable, Equatable, Codable {
    /// 已消毒（去掉 query 與 fragment）——與 `ResourceEvent.url` 同一把尺。
    public let url: String
    /// `ResourceType.rawValue`（`document`、`xhr`、`script`…）。
    public let type: String
    public let httpStatus: Int
    public let durationMS: Double
    public let timestamp: TimeInterval

    public init(url: String, type: String, httpStatus: Int, durationMS: Double,
                timestamp: TimeInterval = Date().timeIntervalSince1970) {
        self.url = url
        self.type = type
        self.httpStatus = httpStatus
        self.durationMS = durationMS
        self.timestamp = timestamp
    }

    /// 「失敗」的定義只寫在這裡一次：4xx／5xx，或者根本沒有回應（0）。
    public static func isFailure(httpStatus: Int) -> Bool {
        httpStatus >= 400 || httpStatus == 0
    }
}

/// 每個 key 各自一個固定容量的環（保留最近 `capacity` 條）。
///
/// 純值型別，`ConsoleEntry` 與失敗請求共用同一個實作 —— 兩份各自寫的
/// 「超過就丟最舊」遲早會在邊界差一格。
public struct PerTabRing<Element: Sendable>: Sendable {
    public let capacity: Int
    private var storage: [UUID: [Element]] = [:]

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public mutating func append(_ element: Element, for tabID: UUID) {
        var items = storage[tabID] ?? []
        items.append(element)
        if items.count > capacity {
            items.removeFirst(items.count - capacity)
        }
        storage[tabID] = items
    }

    /// 由舊到新。
    public func entries(for tabID: UUID) -> [Element] {
        storage[tabID] ?? []
    }

    public mutating func clear(for tabID: UUID) {
        storage.removeValue(forKey: tabID)
    }

    public mutating func removeAll() {
        storage.removeAll()
    }

    /// 目前有資料的分頁數（診斷／測試用）。
    public var tabCount: Int { storage.count }
}

/// 每個分頁最近 50 條 console 警告／錯誤。
///
/// 主執行緒使用（console 回呼與 bridge 的讀取都在主執行緒），所以不加鎖。
@MainActor
public final class TabConsoleStore {

    public static let capacityPerTab = 50

    private var ring = PerTabRing<ConsoleEntry>(capacity: TabConsoleStore.capacityPerTab)

    public init() {}

    public func append(_ entry: ConsoleEntry, for tabID: UUID) {
        ring.append(entry, for: tabID)
    }

    /// 由舊到新。
    public func entries(for tabID: UUID) -> [ConsoleEntry] {
        ring.entries(for: tabID)
    }

    /// 導航開始時清掉：上一頁的錯誤不屬於這一頁。
    public func clear(for tabID: UUID) {
        ring.clear(for: tabID)
    }

    /// 分頁關閉。語義上與 `clear` 相同，分開命名是為了讓呼叫點讀得出意圖。
    public func remove(tabID: UUID) {
        ring.clear(for: tabID)
    }

    public var tabCount: Int { ring.tabCount }
}
