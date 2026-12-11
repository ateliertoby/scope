import Foundation

/// 一次喚醒（還原）的時序紀錄。重複的事件只收第一次；終結之後的遲到回呼不再收。
public struct WakeTrace: Sendable, Equatable {

    public enum Event: String, Sendable, Equatable, CaseIterable {
        /// snapshot（或文字卡片）在畫面上。
        case snapshotShown
        /// 引擎物件建立，還沒有載入。
        case engineCreated
        case loadStarted
        /// 主 frame 載入完成。
        case loadFinished
        /// 捲動位置已套用並讀回確認。
        case scrollApplied
        /// snapshot 收起，使用者見到真頁面。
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
    /// 起點是使用者按下切換的那一刻，不是建引擎那一刻。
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

    /// 回 `false` 代表被丟掉（重複，或者已經終結）。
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

    /// 由 `startedAt` 到主 frame 載入完成。
    public var millisecondsToInteractive: Double? {
        guard let finish = time(.loadFinished) else { return nil }
        return finish.timeIntervalSince(startedAt) * 1000
    }

    /// 由 `startedAt` 到引擎換到最上層。
    public var millisecondsToEngineShown: Double? {
        guard let shown = time(.engineShown) else { return nil }
        return shown.timeIntervalSince(startedAt) * 1000
    }

    /// snapshot 到引擎建立的間隔。**正數**才是正確次序（先有圖，後有引擎）。
    public var snapshotLead: TimeInterval? {
        guard let snapshot = time(.snapshotShown), let engine = time(.engineCreated) else {
            return nil
        }
        return engine.timeIntervalSince(snapshot)
    }

    public var scrollRestored: Bool {
        ScrollCapture.isRestored(target: scrollTarget, actual: scrollActual)
    }

    /// 每個事件必需的前置事件。
    private static let requires: [Event: [Event]] = [
        .loadStarted: [.engineCreated],
        .loadFinished: [.engineCreated],
        .scrollApplied: [.loadFinished],
        .engineShown: [.engineCreated]
    ]

    /// 次序問題的描述，空陣列 = 沒有問題。不用 `precondition`：這是產品路徑，不應該 crash。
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
