import Foundation
import Testing

import Browser
import Content

/// C2：頁內搜尋的 `n/m` 語義。
///
/// 這一組全部是純值運算 —— 沒有 CEF、沒有視窗。理由與 M2 的
/// `ObservationModel` 一樣：把「哪個數字該顯示」與「怎樣從引擎拿到數字」
/// 分開，前者就可以被鎖死，而 bug 幾乎都出在前者（顯示了上一個查詢的數字、
/// 把「未到」畫成 0、把「沒有」畫成空白）。
@Suite("頁內搜尋狀態")
struct FindStateTests {

    private func state(query: String, count: Int?, ordinal: Int?) -> FindState {
        var s = FindState()
        s.isOpen = true
        s.query = query
        s.matchCount = count
        s.activeOrdinal = ordinal
        return s
    }

    @Test("未開 find bar：不顯示任何數字")
    func closedShowsNothing() {
        #expect(FindState().summary == "")
    }

    @Test("開了但未打字：不顯示 0/0")
    func emptyQueryShowsNothing() {
        #expect(state(query: "", count: nil, ordinal: nil).summary == "")
    }

    @Test("打了字但結果未到：顯示省略號，不是 0/0")
    func pendingShowsEllipsis() {
        // `0/0` 的意思是「找過了，一個都沒有」。結果未到時顯示它，
        // 等於對使用者說了一句未經查證的話。
        #expect(state(query: "abc", count: nil, ordinal: nil).summary == "…")
    }

    @Test("有結果：n/m")
    func plainResult() {
        #expect(state(query: "abc", count: 17, ordinal: 3).summary == "3/17")
    }

    @Test("找不到：0/0（不是空白）")
    func noMatchShowsZero() {
        // 空白與「還沒搜」分不出來，而這兩件事對使用者的意思完全不同。
        #expect(state(query: "zzz", count: 0, ordinal: 0).summary == "0/0")
    }

    @Test("ordinal 不合理時顯示 –/m，不假裝是第 0 個")
    func bogusOrdinalIsNotShown() {
        #expect(state(query: "abc", count: 5, ordinal: 0).summary == "–/5")
        #expect(state(query: "abc", count: 5, ordinal: 9).summary == "–/5")
    }

    @Test("換字會清掉舊數字：不會短暫顯示上一個查詢的結果")
    func newQueryClearsStaleCount() {
        var s = state(query: "a", count: 17, ordinal: 3)
        s.beginSearch("ab")
        #expect(s.matchCount == nil)
        #expect(s.activeOrdinal == nil)
        #expect(s.summary == "…")
    }

    @Test("上一個查詢遲到的結果會被丟掉")
    func staleResultIsDropped() {
        var s = state(query: "ab", count: nil, ordinal: nil)
        s.lastIdentifier = 7
        s.beginSearch("abc")

        // identifier 6 是「ab」那次的回報，遲到了。
        let accepted = s.apply(FindResult(identifier: 6, matchCount: 17,
                                          activeOrdinal: 1, isFinal: true))
        #expect(accepted == false)
        #expect(s.matchCount == nil, "遲到的結果不可以變成新查詢的答案")

        // identifier 9 是「abc」這一代。
        // 注意：`apply` 是 mutating，不能直接寫在 `#expect` 裡面 ——
        // 巨集會把它包進 autoclosure，而 autoclosure 不接受 mutating 呼叫。
        let fresh = s.apply(FindResult(identifier: 9, matchCount: 2, activeOrdinal: 1, isFinal: true))
        #expect(fresh)
        #expect(s.summary == "1/2")
    }

    @Test("同一個搜尋的重複回報會更新，不算遲到")
    func repeatedResultSameIdentifier() {
        var s = state(query: "abc", count: nil, ordinal: nil)
        s.lastIdentifier = 4
        let first = s.apply(FindResult(identifier: 4, matchCount: 17, activeOrdinal: 1, isFinal: false))
        let second = s.apply(FindResult(identifier: 4, matchCount: 17, activeOrdinal: 2, isFinal: true))
        #expect(first)
        #expect(second)
        #expect(s.summary == "2/17")
    }

    @Test("關掉之後「找下一個」不可用（否則 ⌘G 會在看不見的搜尋裡跳）")
    func closedCannotStep() {
        var s = state(query: "abc", count: 17, ordinal: 3)
        #expect(s.canStep)
        s.close()
        #expect(!s.canStep)
    }

    @Test("關掉之後：數字清空、查詢字保留")
    func closeKeepsQuery() {
        var s = state(query: "abc", count: 17, ordinal: 3)
        s.close()
        #expect(s.query == "abc", "⌘F 再開應該見到上次的字")
        #expect(s.matchCount == nil)
        #expect(s.summary == "")
    }
}

/// C2：搜尋狀態**逐 tab**。
///
/// 這是 C2 最容易寫錯而不自知的一格：把狀態放在 find bar 上（只有一個），
/// 切 tab 就會見到上一個 tab 的 `3/17`，而且切回去也回不來。
@Suite("逐 tab 搜尋狀態")
@MainActor
struct FindRoutingTests {

    private func makeStore() -> (TabStore, FakeSurface, FakeSurface) {
        let store = TabStore { FakeSurface(frame: .zero) }
        store.newTab(url: URL(string: "https://one.example")!)
        store.newTab(url: URL(string: "https://two.example")!)
        let first = store.tabs[0].surface as! FakeSurface
        let second = store.tabs[1].surface as! FakeSurface
        return (store, first, second)
    }

    @Test("結果只寫進回報的那個 tab")
    func resultLandsOnReportingTab() {
        let (store, first, second) = makeStore()
        store.surface(first, didFind: FindResult(identifier: 1, matchCount: 17,
                                                 activeOrdinal: 1, isFinal: true))
        #expect(store.tabs[0].find.matchCount == 17)
        #expect(store.tabs[1].find.matchCount == nil, "另一個 tab 不可以被順便寫入")
        _ = second
    }

    @Test("切走再切回來：狀態仍在")
    func stateSurvivesTabSwitch() {
        let (store, first, _) = makeStore()
        store.surface(first, didFind: FindResult(identifier: 1, matchCount: 3,
                                                 activeOrdinal: 2, isFinal: true))
        store.activate(store.tabs[1].id)
        #expect(store.activeTab?.find.matchCount == nil)
        store.activate(store.tabs[0].id)
        #expect(store.activeTab?.find.summary == "")  // 未開 bar → 不顯示
        #expect(store.activeTab?.find.matchCount == 3)
        #expect(store.activeTab?.find.activeOrdinal == 2)
    }

    @Test("遲到的結果不通知 UI")
    func staleResultDoesNotNotify() {
        let (store, first, _) = makeStore()
        var notifications = 0
        store.onFindChange = { _ in notifications += 1 }

        store.surface(first, didFind: FindResult(identifier: 5, matchCount: 4,
                                                 activeOrdinal: 1, isFinal: true))
        #expect(notifications == 1)

        // 更舊的 identifier：屬於上一個搜尋，直接丟掉。
        store.surface(first, didFind: FindResult(identifier: 3, matchCount: 99,
                                                 activeOrdinal: 1, isFinal: true))
        #expect(notifications == 1, "沒有變就不該重畫")
        #expect(store.tabs[0].find.matchCount == 4)
    }

    // MARK: - C2：補啟動的重試（2026-11-12）

    @Test("補啟動送過一次之後，ordinal 仍然是 0 → 可以重試")
    func retryAllowedWhenOrdinalStaysZero() {
        var state = FindState()
        state.beginSearch("swift")
        #expect(state.needsActivation == false, "還沒有結果，不需要補")

        state.apply(FindResult(identifier: 1, matchCount: 17, activeOrdinal: 0, isFinal: true))
        #expect(state.needsActivation, "有 17 個但 ordinal=0 → 要補一次")
        state.noteActivationSent()
        #expect(state.needsActivation == false, "送過就不再自動送（避免每收到一次結果就補一次）")
        #expect(state.canRetryActivation, "ordinal 仍然是 0 → 允許重試")

        // 重試一次仍然沒有用 → 仍然可以（上限 3）
        state.noteActivationSent()
        #expect(state.canRetryActivation)
        state.noteActivationSent()
        #expect(state.canRetryActivation == false, "3 次之後停止：再送只是重複同一個請求")
    }

    @Test("有了 active match 就不需要重試")
    func noRetryOnceActivated() {
        var state = FindState()
        state.beginSearch("swift")
        state.apply(FindResult(identifier: 1, matchCount: 17, activeOrdinal: 0, isFinal: true))
        state.noteActivationSent()
        state.apply(FindResult(identifier: 2, matchCount: 17, activeOrdinal: 1, isFinal: true))
        #expect(state.canRetryActivation == false)
        #expect(state.needsActivation == false)
    }

    @Test("改了查詢字 → 重試計數歸零（新的一次搜尋）")
    func newSearchResetsAttempts() {
        var state = FindState()
        state.beginSearch("a")
        state.apply(FindResult(identifier: 1, matchCount: 3, activeOrdinal: 0, isFinal: true))
        state.noteActivationSent()
        #expect(state.activationAttempts == 1)

        state.beginSearch("ab")
        #expect(state.activationAttempts == 0)
        #expect(state.needsActivation == false, "新搜尋還沒有結果")
    }

    @Test("沒有結果（0 個匹配）時不重試")
    func noRetryWithoutMatches() {
        var state = FindState()
        state.beginSearch("zzzz")
        state.apply(FindResult(identifier: 1, matchCount: 0, activeOrdinal: 0, isFinal: true))
        #expect(state.needsActivation == false)
        #expect(state.canRetryActivation == false, "沒有東西可以啟動，重試只會白送")
    }
}
