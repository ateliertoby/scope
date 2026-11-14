import Foundation
import Testing
@testable import Browser
@testable import Shell

/// M3 C6：捲動位置的登錄表。
///
/// 這一層之所以值得一組測試，是因為它有兩條**不同**的失敗規則：
/// 頁面回報失敗要保留舊值（一個壞回報不應該令已知位置消失），強制讀取
/// 失敗要清掉（那一刻真的讀不到，留著就是假裝我們知道）。兩條規則寫反了
/// 完全不會有編譯錯誤，而症狀都是「還原之後位置不對」。
@Suite("捲動位置登錄表")
@MainActor
struct ScrollRegistryTests {

    private let id = UUID()

    @Test("頁面回報：好值寫進去、壞值不動舊的")
    func reportKeepsLastKnownOnGarbage() {
        let registry = ScrollRegistry()
        registry.noteReport("1234.5", for: id)
        #expect(registry.value(for: id) == 1234.5)

        for garbage in ["__ERR__boom", "(逾時)", "(頁面未就緒)", "", "inf", "-3"] {
            registry.noteReport(garbage, for: id)
            #expect(registry.value(for: id) == 1234.5, "壞回報 \(garbage) 不應該清掉已知位置")
        }
        #expect(registry.reportMisses == 6)
        #expect(registry.reportCount == 7)
    }

    @Test("強制讀取失敗：清掉，不是保留")
    func forcedFailureClears() {
        let registry = ScrollRegistry()
        registry.noteReport("800", for: id)
        #expect(registry.value(for: id) == 800)

        let generation = registry.beginCapture(for: id)
        registry.completeCapture(nil, generation: generation, for: id)
        #expect(registry.value(for: id) == nil, "這一刻讀不到 → 不知道，不是沿用上一個值")
        #expect(registry.forcedMisses == 1)
    }

    @Test("強制讀取：舊的 generation 回覆被丟掉")
    func staleGenerationIsDropped() {
        let registry = ScrollRegistry()
        let first = registry.beginCapture(for: id)
        let second = registry.beginCapture(for: id)   // 使用者快速切了兩次
        registry.completeCapture("111", generation: second, for: id)
        registry.completeCapture("222", generation: first, for: id)  // 遲到的舊回覆
        #expect(registry.value(for: id) == 111)
        #expect(registry.supersededCount == 1)
    }

    @Test("兩個來源寫同一格：後到的為準")
    func lastWriterWins() {
        let registry = ScrollRegistry()
        registry.noteReport("100", for: id)
        let generation = registry.beginCapture(for: id)
        registry.completeCapture("200", generation: generation, for: id)
        #expect(registry.value(for: id) == 200)

        // 頁面在強制讀取之後又回報了一次 → 那個才是最新的。
        registry.noteReport("300", for: id)
        #expect(registry.value(for: id) == 300)
    }

    @Test("取走之後同一個值不會再被讀到")
    func takeRemoves() {
        let registry = ScrollRegistry()
        registry.noteReport("500", for: id)
        #expect(registry.take(for: id) == 500)
        #expect(registry.value(for: id) == nil)
        #expect(registry.take(for: id) == nil)
    }

    @Test("關掉分頁：位置一併清掉")
    func discardClears() {
        let registry = ScrollRegistry()
        registry.noteReport("42", for: id)
        registry.discard(for: id)
        #expect(registry.value(for: id) == nil)
    }

    // MARK: - 還原進行中的目標（M3 C7）

    /// 這一組鎖的是回歸量出來的那個 bug：慢頁在載入途中回報 0，而 5 秒
    /// 自動寫入把那個 0 寫進資料庫，抹掉使用者記得的位置（實測頁面 16 秒
    /// 才載完，機器忙的時候很容易）。修法是「目標還在飛的時候，目標優先」。
    @Test("還原中：頁面回報 0 不會抹掉目標")
    func restoreTargetWinsOverReport() {
        let registry = ScrollRegistry()
        registry.noteReport("3000", for: id)
        registry.beginRestore(3000, for: id)
        // 新載入的頁面就在頂部，所以它一定先回報 0。
        registry.noteReport("0", for: id)
        #expect(registry.value(for: id) == 3000, "還原未完成時，0 不可以蓋掉目標")

        registry.endRestore(for: id)
        #expect(registry.value(for: id) == 0, "還原結束之後，回報重新話事")
    }

    @Test("還原中休眠：取走的是目標，而且不再留住")
    func takePrefersRestoreTarget() {
        let registry = ScrollRegistry()
        registry.beginRestore(1234, for: id)
        #expect(registry.take(for: id) == 1234)
        #expect(registry.value(for: id) == nil)
        #expect(registry.restoringCount == 0)
    }

    @Test("關掉分頁：還原目標一併清掉")
    func discardClearsRestoreTarget() {
        let registry = ScrollRegistry()
        registry.beginRestore(777, for: id)
        registry.discard(for: id)
        #expect(registry.value(for: id) == nil)
        #expect(registry.restoringCount == 0)
    }

    @Test("摘要講得出「知道几个」與「在頂部几个」")
    func summaryMentionsKnown() {
        let registry = ScrollRegistry()
        registry.noteReport("0", for: id)
        registry.noteReport("900", for: UUID())
        #expect(registry.summary.contains("已知 2 個"))
        #expect(registry.summary.contains("其中 1 個在頂部"))
    }
}

/// 頁面那一支監聽器的契約。
///
/// 它沒有辦法在單元測試裡真的跑（要一個 renderer），但它的**格式**是殼層與
/// 引擎之間的協議，而那一段是可以鎖住的：改錯一個字母的後果是「所有分頁
/// 的位置永遠是 0」，而畫面上完全看不出來。
@Suite("捲動回報的 JS 契約")
struct ScrollWatchScriptTests {

    private let script = ScrollCapture.watchExpression

    @Test("認得出來的那個通道前綴（token 0）")
    func usesReservedTokenZero() {
        #expect(script.contains("'SCOPE:0:'"))
    }

    @Test("同一個文件只裝一次")
    func installsOnce() {
        #expect(script.contains("__scopeScrollWatch"))
    }

    @Test("有節流：不是每個 scroll 事件都送")
    func throttles() {
        #expect(script.contains("setTimeout"))
        #expect(script.contains("300"))
    }

    @Test("監聽器是被動的（不阻塞捲動）")
    func passiveListener() {
        #expect(script.contains("passive: true"))
    }

    @Test("不含結束標籤（HTML tokenizer 不認識 JS 註解，C5 的教訓）")
    func containsNoScriptEndTag() {
        #expect(!script.contains("</script"))
    }
}
