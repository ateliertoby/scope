import Foundation

/// 一次頁內搜尋的回報（`OnFindResult` 的純值版本）。
/// 不含 `CefRect`：它是 CEF 座標，與 AppKit 上下翻轉。
public struct FindResult: Equatable, Sendable {

    /// CEF 給這次搜尋的遞增編號。同一次搜尋會有多個回報。
    public var identifier: Int
    public var matchCount: Int
    /// 目前停在第幾個（1 起算；`matchCount == 0` 時是 0）。
    public var activeOrdinal: Int
    public var isFinal: Bool

    public init(identifier: Int, matchCount: Int, activeOrdinal: Int, isFinal: Bool) {
        self.identifier = identifier
        self.matchCount = matchCount
        self.activeOrdinal = activeOrdinal
        self.isFinal = isFinal
    }
}

/// 一個分頁的頁內搜尋狀態（逐 tab，存在 `TabModel`）。
public struct FindState: Equatable, Sendable {

    /// 關掉 find bar 之後仍然保留，供下次 ⌘F 使用。
    public var query: String = ""

    /// `nil` 代表還沒有結果；`0` 代表找過但一個都沒有。
    public var matchCount: Int?

    /// 1 起算；0 代表還沒有 active match。
    public var activeOrdinal: Int?

    public var isOpen: Bool = false

    /// 新搜尋還沒有 active match（Chromium 會回報 ordinal = 0），要補送一次 `findNext`。
    public var pendingActivation = false

    /// 已補送 `findNext` 的次數（上限 3）。Chromium 仍在收尾第一次搜尋時，補送的那一次可能被吃掉。
    public private(set) var activationAttempts: Int = 0

    /// 見過的最大 identifier，用來丟掉上一個查詢遲到的結果（`Find()` 不接受自訂編號）。
    public var lastIdentifier: Int = 0

    public init() {}

    public init(query: String = "", matchCount: Int? = nil, activeOrdinal: Int? = nil) {
        self.query = query
        self.matchCount = matchCount
        self.activeOrdinal = activeOrdinal
    }

    /// 使用者改了查詢字。清掉舊的計數，因為新字還沒有結果。
    public mutating func beginSearch(_ text: String) {
        query = text
        matchCount = nil
        activeOrdinal = nil
        pendingActivation = true
        activationAttempts = 0
    }

    /// 結果到了但仍然沒有 active match，需要補一次 `findNext`。
    public var needsActivation: Bool {
        pendingActivation && (matchCount ?? 0) > 0 && (activeOrdinal ?? 0) == 0
    }

    /// 補送過但 ordinal 仍然是 0，可以再試（有上限）。
    public var canRetryActivation: Bool {
        !pendingActivation
            && (matchCount ?? 0) > 0
            && (activeOrdinal ?? 0) == 0
            && activationAttempts < 3
    }

    public mutating func noteActivationSent() {
        activationAttempts += 1
        pendingActivation = false
    }

    /// 回傳 `true` 代表這個回報有被採用（呼叫者要重畫）。
    @discardableResult
    public mutating func apply(_ result: FindResult) -> Bool {
        // 上一個查詢的遲到回報。
        guard result.identifier >= lastIdentifier else { return false }
        lastIdentifier = result.identifier
        matchCount = result.matchCount
        activeOrdinal = result.activeOrdinal
        return true
    }

    /// 清掉計數，保留查詢字。
    public mutating func close() {
        isOpen = false
        matchCount = nil
        activeOrdinal = nil
    }

    /// 顯示用的 `n/m`。未開 find bar 或未打字是空字串；結果未到是 `…`。
    public var summary: String {
        guard isOpen, !query.isEmpty else { return "" }
        guard let count = matchCount else { return "…" }
        guard count > 0 else { return "0/0" }
        // ordinal 應該是 1…count；0 或超出範圍時顯示 `–/m`。
        guard let ordinal = activeOrdinal, (1...count).contains(ordinal) else {
            return "–/\(count)"
        }
        return "\(ordinal)/\(count)"
    }

    /// 要看 `isOpen`：關掉 bar 之後查詢字仍然保留，但 ⌘G 不應該再捲動頁面。
    public var canStep: Bool { isOpen && !query.isEmpty }
}
