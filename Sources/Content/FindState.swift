import Foundation

/// 一次頁內搜尋的回報（`CefFindHandler::OnFindResult` 的純值版本）。
///
/// 刻意不用 CEF 的 `CefRect`：殼層不需要知道 highlight 在畫面哪一格
/// （那是「畫在哪裡」，不是「找到幾個」），而 Rect 的座標系是 CEF 的 window 座標，
/// 一傳出來就會有人拿它去跟 AppKit 的 frame 比較，然後差一個上下翻轉。
public struct FindResult: Equatable, Sendable {

    /// CEF 給這次搜尋的遞增編號。同一次搜尋會有多個回報（`finalUpdate`）。
    public var identifier: Int
    /// 目前找到幾個。
    public var matchCount: Int
    /// 目前停在第幾個（**1 起算**；`matchCount == 0` 時是 0）。
    public var activeOrdinal: Int
    /// 這是不是這次搜尋的最後一次回報。
    public var isFinal: Bool

    public init(identifier: Int, matchCount: Int, activeOrdinal: Int, isFinal: Bool) {
        self.identifier = identifier
        self.matchCount = matchCount
        self.activeOrdinal = activeOrdinal
        self.isFinal = isFinal
    }
}

/// 一個分頁的頁內搜尋狀態。
///
/// **逐 tab**：這個型別活在 `TabModel` 上面，所以「切 tab 之後看到別人的 `3/17`」
/// 在型別層面就不可能發生。這與 M2 的歸因逐 tab 是同一個道理 —— 那種 bug
/// 不是「寫錯了某一行」，而是「狀態放錯層」，測不到也看不出來。
public struct FindState: Equatable, Sendable {

    /// 使用者打的字。**關掉 find bar 之後仍然保留**：⌘F 再開應該見到上次的字
    /// （Chrome／Safari 都是這樣），而不是每次重新打。
    public var query: String = ""

    /// 找到幾個。`nil` 代表「還沒有結果」—— 與 `0`（找過，但一個都沒有）
    /// 是不同的事實，混在一起就會出現「打到一半顯示 0/0」那種假答案。
    public var matchCount: Int?

    /// 目前第幾個（1 起算）。
    public var activeOrdinal: Int?

    /// 這次搜尋是不是已經停了（ESC、關 tab）。
    public var isOpen: Bool = false

    /// 剛開始的搜尋還沒有 active match（Chromium 會回報 ordinal = 0）。
    ///
    /// `beginSearch` 設為 true；殼層見到「有結果但 ordinal 仍然是 0」時
    /// 補送一次 `findNext` 把第一個 match 變成 active，然後清掉這個旗標。
    /// 只做一次是刻意的 —— 見 `activateFirstMatchIfNeeded`。
    public var pendingActivation = false

    /// 見過的最大 identifier。用來丟掉**上一個查詢遲到的結果**。
    ///
    /// CEF 的 `Find()` 沒有 identifier 參數（它不是我們發的號），所以無法
    /// 用「請求編號」對帳；只能靠它自己給的遞增編號做單調檢查。
    /// 沒有這一條的話，快速打字時會出現「打完 `abc`，畫面顯示 `a` 的 17 個」，
    /// 而且重現不了（要剛好卡在那個時間窗）。
    public var lastIdentifier: Int = 0

    public init() {}

    public init(query: String = "", matchCount: Int? = nil, activeOrdinal: Int? = nil) {
        self.query = query
        self.matchCount = matchCount
        self.activeOrdinal = activeOrdinal
    }

    /// 使用者改了查詢字。
    ///
    /// 一定會**清掉舊的計數**：新字還沒有結果，沿用舊數字等於顯示一個
    /// 看起來很確定的錯答案。
    public mutating func beginSearch(_ text: String) {
        query = text
        matchCount = nil
        activeOrdinal = nil
        pendingActivation = true
    }

    /// 結果到了，但仍然沒有 active match → 需要補一次 `findNext`。
    public var needsActivation: Bool {
        pendingActivation && (matchCount ?? 0) > 0 && (activeOrdinal ?? 0) == 0
    }

    /// 收下一次回報。回傳 `true` 代表這個回報有被採用（呼叫者要重畫）。
    @discardableResult
    public mutating func apply(_ result: FindResult) -> Bool {
        // 比見過的細 → 是上一個查詢的遲到回報，丟掉。
        guard result.identifier >= lastIdentifier else { return false }
        lastIdentifier = result.identifier
        matchCount = result.matchCount
        activeOrdinal = result.activeOrdinal
        return true
    }

    /// 關掉 find bar：清掉高亮與計數，**保留查詢字**。
    public mutating func close() {
        isOpen = false
        matchCount = nil
        activeOrdinal = nil
    }

    /// 顯示用的 `n/m`。
    ///
    /// 三種「沒有數字」的情況分得很清楚，因為它們對使用者代表不同的事：
    /// - 未開 find bar → 空字串（不是 `0/0`：那會被讀成「找過了，沒有」）
    /// - 開了但未打字的 → 空字串（提示語由輸入框的 placeholder 負責）
    /// - 打了字但結果未到 → `…`（M2 立的規矩：量不到就不裝作有值）
    public var summary: String {
        guard isOpen, !query.isEmpty else { return "" }
        guard let count = matchCount else { return "…" }
        guard count > 0 else { return "0/0" }
        // ordinal 應該是 1…count。若引擎給 0（或超出範圍），顯示 `–/m`：
        // 顯示一個錯的「第 0 個」比顯示「不知道第幾個」更糟。
        guard let ordinal = activeOrdinal, (1...count).contains(ordinal) else {
            return "–/\(count)"
        }
        return "\(ordinal)/\(count)"
    }

    /// 有沒有東西可以「找下一個」。
    ///
    /// 包含 `isOpen`：關掉 bar 之後查詢字仍然保留（下次 ⌘F 用），
    /// 但「找下一個」不應該還可按 —— 否則 ⌘G 會在一個看不見的搜尋裡
    /// 跳來跳去，頁面自己捲動，使用者不知道為甚麼。
    public var canStep: Bool { isOpen && !query.isEmpty }
}
