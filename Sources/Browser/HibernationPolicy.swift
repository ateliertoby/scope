import Foundation

/// 休眠的七個守衛。宣告次序有意義：`GuardState.firstBlocker` 依它回報原因。
public enum HibernationGuard: String, Sendable, CaseIterable {
    /// 有 `<video>`／`<audio>` 在播（未靜音、未暫停）。
    case playingMedia
    /// 有使用者輸入但未提交的表單內容。
    case unsubmittedForm
    case activeDownload
    /// find bar 開著而且有 query。
    case findBar
    case loading
    /// 目前這一頁是 POST 的結果，重新載入會重送表單。
    case postResultPage
    /// 有 JS 對話盒開著，`CloseBrowser` 會卡住。
    case jsDialog
}

public enum GuardVerdict: String, Sendable, Equatable, CaseIterable {
    case safe
    case unsafe
    /// 答不出來（逾時、未就緒、沒有這個能力）。與 `unsafe` 一樣不休眠，但理由要分開記。
    case unknown
}

/// 七個守衛的答案集合。**未設定的一律視為 `.unknown`，未知就不休眠。**
public struct GuardState: Sendable, Equatable {

    private var verdicts: [HibernationGuard: GuardVerdict]

    public static let unanswered = GuardState()

    public init() {
        self.verdicts = [:]
    }

    /// 沒有列出的守衛仍然是未知。
    public init(_ pairs: [(HibernationGuard, GuardVerdict)]) {
        self.verdicts = [:]
        for (guardName, verdict) in pairs {
            verdicts[guardName] = verdict
        }
    }

    public static func all(_ verdict: GuardVerdict) -> GuardState {
        var state = GuardState()
        for guardName in HibernationGuard.allCases {
            state.verdicts[guardName] = verdict
        }
        return state
    }

    public mutating func set(_ guardName: HibernationGuard, _ verdict: GuardVerdict) {
        verdicts[guardName] = verdict
    }

    public func verdict(for guardName: HibernationGuard) -> GuardVerdict {
        verdicts[guardName] ?? .unknown
    }

    public var isAllSafe: Bool {
        firstBlocker == nil
    }

    /// 第一個攔下來的守衛；`nil` = 全部明確安全。
    /// 先找「不安全」再找「未知」：JS 對話盒會令其他探針逾時變成未知，要回報的是真正原因。
    public var firstBlocker: (HibernationGuard, GuardVerdict)? {
        for guardName in HibernationGuard.allCases where verdict(for: guardName) == .unsafe {
            return (guardName, .unsafe)
        }
        for guardName in HibernationGuard.allCases where verdict(for: guardName) == .unknown {
            return (guardName, .unknown)
        }
        return nil
    }
}

/// 為甚麼**不**休眠。
public enum KeepReason: Sendable, Equatable {
    /// 優先於一切。
    case activeTab
    case tooRecent(idle: TimeInterval, threshold: TimeInterval)
    /// 守衛的答案是 `.unsafe` 或 `.unknown`。
    case guardBlocked(HibernationGuard, GuardVerdict)

    public var summary: String {
        switch self {
        case .activeTab:
            return "前景分頁"
        case .tooRecent(let idle, let threshold):
            return String(format: "背景 %.1fs（門檻 %.0fs）", idle, threshold)
        case .guardBlocked(let guardName, let verdict):
            switch verdict {
            case .safe:
                // 不可能走到：`safe` 不會攔。
                return "\(guardName.rawValue)：安全"
            case .unsafe:
                return "擋住：\(guardName.rawValue)"
            case .unknown:
                return "未知：\(guardName.rawValue)"
            }
        }
    }
}

public enum HibernationDecision: Sendable, Equatable {
    case hibernate
    case keep(KeepReason)
}

public struct HibernationCandidate: Sendable, Equatable {
    public let id: UUID
    public let isActive: Bool
    /// 距離上一次在前景（或最後一次互動）多少秒。
    public let idleFor: TimeInterval
    public let guards: GuardState

    public init(id: UUID, isActive: Bool, idleFor: TimeInterval, guards: GuardState) {
        self.id = id
        self.isActive = isActive
        self.idleFor = idleFor
        self.guards = guards
    }
}

/// 休眠的決策。純函數。
public enum HibernationPolicy {

    public static let defaultThreshold: TimeInterval = 15 * 60

    /// 次序固定：前台 → 不夠久 → 守衛（任何一個不是 `safe` 就不休眠）。`idleFor >= threshold` 就算夠久。
    public static func decide(
        isActive: Bool,
        idleFor: TimeInterval,
        threshold: TimeInterval = defaultThreshold,
        guards: GuardState
    ) -> HibernationDecision {

        if isActive {
            return .keep(.activeTab)
        }

        // 負的門檻當成 0（不用等）。
        let need = max(0, threshold)
        // 負數（時鐘往回跳）、`inf` 與 `NaN` 一律當 0，不可以被當成「很久沒動」。
        let idle = idleFor.isFinite ? max(0, idleFor) : 0

        guard idle >= need else {
            return .keep(.tooRecent(idle: idleFor, threshold: threshold))
        }

        if let (guardName, verdict) = guards.firstBlocker {
            return .keep(.guardBlocked(guardName, verdict))
        }

        return .hibernate
    }

    /// 一次只挑一個：**最久沒動**的。`idleFor` 相同時用 UUID 排，令結果固定。
    public static func nextToHibernate(
        _ candidates: [HibernationCandidate],
        threshold: TimeInterval = defaultThreshold
    ) -> UUID? {
        var best: (id: UUID, idle: TimeInterval)?
        for candidate in candidates {
            guard case .hibernate = decide(isActive: candidate.isActive,
                                          idleFor: candidate.idleFor,
                                          threshold: threshold,
                                          guards: candidate.guards) else { continue }
            guard let current = best else {
                best = (candidate.id, candidate.idleFor)
                continue
            }
            if candidate.idleFor > current.idle
                || (candidate.idleFor == current.idle
                    && candidate.id.uuidString < current.id.uuidString) {
                best = (candidate.id, candidate.idleFor)
            }
        }
        return best?.id
    }
}
