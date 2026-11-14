import Foundation

/// 七個守衛。
///
/// **為甚麼是 enum 不是七個 `Bool`**：守衛的答案有三種（安全／不安全／**未知**），
/// `Bool` 只有兩種。把「未知」硬塞進 `false` 之後，它與「明確不安全」會共用同一個
/// 理由，於是 log 上永遠看不出「這個分頁為甚麼一直不休眠」—— 而實務上最常見的
/// 原因正是「某個守衛答不出來」（JS 逾時、下載狀態未收到、頁面未就緒），
/// 不是「它真的在播片」。
///
/// 順序有意義：`GuardState.firstBlocker` 依這個宣告次序回報第一個攔下來的原因，
/// 所以多個守衛同時不合格時，理由仍然是固定的。大致按「使用者最在意」排。
public enum HibernationGuard: String, Sendable, CaseIterable {
    /// 有 `<video>`／`<audio>` 在播（未靜音、未暫停、進度在動）。
    case playingMedia
    /// 有未提交的表單內容（使用者打了字還沒送出）。
    case unsubmittedForm
    /// 這個分頁正在下載東西。
    case activeDownload
    /// find bar 開著而且有 query（休眠會令高亮與「3/17」一齊消失）。
    case findBar
    /// 仍在載入。載入到一半關掉，等於把一個「本來會好」的分頁丟掉。
    case loading
    /// 目前這一頁是 POST 的結果。重新載入會變成重送表單（或者 404）。
    case postResultPage
    /// 有 JS 對話盒（`alert`／`confirm`）開著 —— `CloseBrowser` 會卡住。
    case jsDialog
}

/// 一個守衛的答案。**三態，不是 bool**。
public enum GuardVerdict: String, Sendable, Equatable, CaseIterable {
    /// 明確安全。
    case safe
    /// 明確不安全。
    case unsafe
    /// 答不出來（逾時、未就緒、沒有這個能力）。
    ///
    /// 在決策上它與 `unsafe` 等價（都不休眠），但**理由要分開記**：
    /// 「未知」是我們自己的問題，值得修；「不安全」是使用者的狀態，不該修。
    case unknown
}

/// 七個守衛的答案集合。
///
/// 未設定的守衛一律視為 `.unknown` —— 這是刻意的：**忘了問就等於未知，未知就不休眠**。
/// 反過來（預設安全）的話，任何一條新加守衛在還沒接線之前都會變成「永遠放行」，
/// 而那種錯在畫面上完全看不出來。
public struct GuardState: Sendable, Equatable {

    private var verdicts: [HibernationGuard: GuardVerdict]

    /// 全部未知。這是預設值，也是「未接線」的樣子。
    public static let unanswered = GuardState()

    public init() {
        self.verdicts = [:]
    }

    /// 由一組答案建立。沒有列出的守衛仍然是未知。
    public init(_ pairs: [(HibernationGuard, GuardVerdict)]) {
        self.verdicts = [:]
        for (guardName, verdict) in pairs {
            verdicts[guardName] = verdict
        }
    }

    /// 全部同一個答案。測試與「所有能力都沒有」的降級路徑用。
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

    /// 七個守衛全部明確安全。
    public var isAllSafe: Bool {
        firstBlocker == nil
    }

    /// 第一個攔下來的守衛。`nil` = 七個都明確安全。
    ///
    /// **兩輪：先找「明確不安全」，再找「未知」。** 兩輪各自依
    /// `HibernationGuard` 的宣告次序，所以結果仍然是固定的。
    ///
    /// 為甚麼不直接用宣告次序一輪掃完（C5 之前是那樣）：有些守衛答不出來
    /// 是**因為**另一個守衛的狀態。最明顯的一例是 JS 對話盒 —— `alert()`
    /// 會阻塞 renderer，於是「有沒有影片在播」與「有沒有未提交表單」兩條
    /// 都逾時變成未知，而它們排在 `jsDialog` 之前。一輪掃完的話，log 會寫
    /// 「未知：playingMedia」，而真正的原因是「有一個 alert 開著」——
    /// 那會令查問題的人去看錯的地方。
    ///
    /// 決策不受影響（未知與不安全都是不休眠），只有「理由」變準。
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
///
/// 這不是除錯字串，是資料：面板的 tooltip、log、以及診斷的斷言都讀它。
/// 所以它是 enum 而不是 `String` —— 「理由」如果可以自由拼，斷言就只能靠
/// 字串包含，而字串包含會隨改字而靜靜失效。
public enum KeepReason: Sendable, Equatable {
    /// 它就在前台。**這一條優先於一切**（使用者正在看的東西不可以被拆掉）。
    case activeTab
    /// 在背景，但還不夠久。
    case tooRecent(idle: TimeInterval, threshold: TimeInterval)
    /// 某個守衛不肯放行（`.unsafe` 或 `.unknown`）。
    case guardBlocked(HibernationGuard, GuardVerdict)

    /// 給 log 與面板 tooltip 的一行字。
    public var summary: String {
        switch self {
        case .activeTab:
            return "前景分頁"
        case .tooRecent(let idle, let threshold):
            return String(format: "背景 %.1fs（門檻 %.0fs）", idle, threshold)
        case .guardBlocked(let guardName, let verdict):
            switch verdict {
            case .safe:
                // 不可能走到（safe 不會攔），但 enum 是公開的，寫出來比 crash 好。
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

/// 一個候選分頁（掃描時由殼層填）。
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

/// 休眠的決策。**沒有一行 AppKit、沒有時鐘、沒有 I/O。**
///
/// 這一層之所以要獨立，是因為它要回答的問題全部是「如果……會不會……」，而
/// 真機上驗證一個 15 分鐘的行為要 15 分鐘，且只得到一個樣本。這裡可以在毫秒內
/// 窮舉七個守衛 × 三種答案 × 邊界值。
public enum HibernationPolicy {

    /// 預設門檻：背景 15 分鐘。
    public static let defaultThreshold: TimeInterval = 15 * 60

    /// 決策。
    ///
    /// 次序是固定的，而且是規格的一部分：
    ///
    /// 1. **在前台** → 不休眠。優先於一切：使用者正在看的分頁就算七個守衛全部
    ///    安全、而且 `idleFor` 是 10^9，也不休眠（計劃的退出條件之一）。
    /// 2. **不夠久** → 不休眠。
    /// 3. **守衛** → 任何一個不是 `safe` 就不休眠（白名單，D5）。
    ///
    /// 邊界：`idleFor >= threshold` 就算逾時。也就是「剛好 15 分 00 秒」可以休眠，
    /// 差 1 毫秒就不行。這個選擇本身不重要，重要的是它被寫死在一條測試裡 ——
    /// 否則 `>=` 與 `>` 的分別會在兩個地方各寫一次，然後不一致。
    public static func decide(
        isActive: Bool,
        idleFor: TimeInterval,
        threshold: TimeInterval = defaultThreshold,
        guards: GuardState
    ) -> HibernationDecision {

        if isActive {
            return .keep(.activeTab)
        }

        // 門檻 <= 0 當作 0：診斷用 `SCOPE_HIB_AFTER=0` 就是「不用等」。
        // 負數沒有意義，但也不應該令所有分頁永遠不合資格（那會令診斷靜靜失效）。
        let need = max(0, threshold)
        // 時間的壞資料**不可以**被當成「很久沒動」：
        //
        // - 負數（時鐘被 NTP 跳回去）→ 當 0，於是「不夠久」。
        // - `+infinity` → 只有 `isFinite` 這一關攔得住（`inf >= need` 為真）。
        // - `NaN` → 其實是 `max(0, .nan)` 回 0 擋住的（Swift 的 `max` 是
        //   `y >= x ? y : x`，而 `nan >= 0` 為假）。也就是說 NaN 這一格是
        //   **兩個巧合**擋住的，不是這個 `isFinite`；兩者都在測試裡釘住，
        //   免得日後有人把 `max` 寫成 `if idleFor < 0 { idle = 0 }`（NaN 會漏過去，
        //   然後 `nan >= need` 為假 → 仍然是 keep，但理由會變成 NaN）。
        let idle = idleFor.isFinite ? max(0, idleFor) : 0

        guard idle >= need else {
            return .keep(.tooRecent(idle: idleFor, threshold: threshold))
        }

        if let (guardName, verdict) = guards.firstBlocker {
            return .keep(.guardBlocked(guardName, verdict))
        }

        return .hibernate
    }

    /// 掃描：一次只挑一個（D3）。
    ///
    /// 挑**最久沒動**的那一個，而不是分頁次序上的第一個。理由：一次只關一個，
    /// 所以次序決定「哪一個先被釋放」；按分頁次序的話，最早該休眠的那個可能
    /// 永遠排到最後（使用者一直開新分頁在前面）。
    ///
    /// 同一個 `idleFor` 時用 UUID 排 —— 不是因為它有意義，而是為了**決定性**：
    /// 回歸裡「偶爾紅」有一半來自「兩個都合格，這次挑到另一個」。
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
