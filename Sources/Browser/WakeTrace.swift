import Foundation

/// 一次喚醒（還原）的時序紀錄。
///
/// 為甚麼要一個型別而不是幾個 `Date` 變數：還原的**次序**是規格
/// （D7：先 snapshot、後引擎），而次序錯了不會有任何症狀 —— 只有計時會
/// 顯示「引擎比 snapshot 更早出現」，而那時使用者見到的是一個白畫面，
/// 不是一個錯誤。所以這裡把「發生過乜、幾時」寫成一份可以斷言的紀錄。
///
/// 三個規矩：
/// - **重複的事件只收第一次**：`didFinishLoading` 在重導向時會來兩次，
///   而第二次不應該把「載入完成」的時間推後。
/// - **終結之後不再收**：逾時放手之後遲到的回呼，若仍然寫進紀錄，
///   會令一個「放棄了」的喚醒看起來像成功（C3 的看門狗已經吃過這一口）。
/// - **次序問題要講出來**（`orderingProblems`），不是靠呼叫者自己記。
public struct WakeTrace: Sendable, Equatable {

    public enum Event: String, Sendable, Equatable, CaseIterable {
        /// snapshot（或文字卡片）在畫面上 —— 使用者見到東西的那一刻。
        case snapshotShown
        /// 引擎物件建立（還沒有載入）。
        case engineCreated
        /// 開始載入網址。
        case loadStarted
        /// 主 frame 載入完成（`didFinishLoading`）。
        case loadFinished
        /// 捲動位置已套用（並讀回確認）。
        case scrollApplied
        /// 引擎那一層換到最上（snapshot 收起）。使用者見到真頁面的那一刻。
        case engineShown
        /// 放棄：逾時、載入失敗、或者分頁不再是前景。
        case abandoned
    }

    public struct Entry: Sendable, Equatable {
        public let event: Event
        public let at: Date
        public let note: String?

        public init(event: Event, at: Date, note: String? = nil) {
            self.event = event
            self.at = at
            self.note = note
        }
    }

    public let tabID: UUID
    /// 起點。**由殼層在「使用者按下切換」那一刻寫入**，不是建引擎那一刻 ——
    /// 後者會把「排隊等下一輪 runloop」的時間免費送給自己。
    public let startedAt: Date

    public private(set) var entries: [Entry] = []
    public private(set) var scrollTarget: Double?
    public private(set) var scrollActual: Double?

    public init(tabID: UUID, startedAt: Date = Date()) {
        self.tabID = tabID
        self.startedAt = startedAt
    }

    // MARK: - 寫

    public var isTerminal: Bool {
        entries.contains { $0.event == .engineShown || $0.event == .abandoned }
    }

    /// 回 `false` 代表這一下被丟掉了（重複，或者已經終結）。
    @discardableResult
    public mutating func record(_ event: Event, at: Date = Date(), note: String? = nil) -> Bool {
        guard !isTerminal else { return false }
        guard !entries.contains(where: { $0.event == event }) else { return false }
        entries.append(Entry(event: event, at: at, note: note))
        return true
    }

    public mutating func noteScroll(target: Double?, actual: Double?) {
        scrollTarget = target
        scrollActual = actual
    }

    // MARK: - 讀

    public func time(_ event: Event) -> Date? {
        entries.first { $0.event == event }?.at
    }

    public var eventNames: [String] { entries.map(\.event.rawValue) }

    /// 「使用者按切換」到「頁面可互動」。
    ///
    /// 用 `startedAt` 而不是 `snapshotShown`：兩者在同一個 runloop，但
    /// `startedAt` 是呼叫者寫進來的，不受我們自己排的次序影響。
    public var millisecondsToInteractive: Double? {
        guard let finish = time(.loadFinished) else { return nil }
        return finish.timeIntervalSince(startedAt) * 1000
    }

    /// 「使用者按切換」到「引擎那一層真的換上去」。
    public var millisecondsToEngineShown: Double? {
        guard let shown = time(.engineShown) else { return nil }
        return shown.timeIntervalSince(startedAt) * 1000
    }

    /// snapshot 與引擎之間隔。D7 要求它是**正數**（先有圖，後有引擎）。
    public var snapshotLead: TimeInterval? {
        guard let snapshot = time(.snapshotShown), let engine = time(.engineCreated) else {
            return nil
        }
        return engine.timeIntervalSince(snapshot)
    }

    public var scrollRestored: Bool {
        ScrollCapture.isRestored(target: scrollTarget, actual: scrollActual)
    }

    /// 每個事件必需的前置事件。缺了就是次序錯了。
    private static let requires: [Event: [Event]] = [
        .loadStarted: [.engineCreated],
        .loadFinished: [.engineCreated],
        .scrollApplied: [.loadFinished],
        .engineShown: [.engineCreated]
    ]

    /// 次序問題，逐條寫成人看得懂的一句話。空陣列 = 沒有問題。
    ///
    /// 這裡刻意**不**用 `precondition`：這些紀錄跑在產品路徑上，
    /// 一個次序錯不應該令使用者失去他的分頁。
    public var orderingProblems: [String] {
        var problems: [String] = []
        for (index, entry) in entries.enumerated() {
            for required in Self.requires[entry.event] ?? [] {
                let before = entries[..<index].contains { $0.event == required }
                if !before {
                    problems.append("\(entry.event.rawValue) 之前沒有 \(required.rawValue)")
                }
            }
        }
        return problems
    }
}
