import Testing
import Foundation
@testable import Browser

/// 捲動位置的解析與還原（M3 C4）。
///
/// 這一組測試存在的理由很具體：「還原到原位」的唯一證據是**讀回來的數字**，
/// 而那條路會經過 `console.log` → 字串 → `Double`。任何一環把「不知道」
/// 變成 0，使用者就會見到「頁面回到頂部，而所有斷言都綠」。
@Suite("捲動位置")
struct ScrollCaptureTests {

    // MARK: - 解析

    @Test("正常的數字")
    func parsesPlainNumbers() {
        #expect(ScrollCapture.parse("0") == 0)
        #expect(ScrollCapture.parse("3000") == 3000)
        #expect(ScrollCapture.parse("3000.5") == 3000.5)
        // 引擎回的是 `String(值)`，所以負零與空白都會出現。
        #expect(ScrollCapture.parse(" 1234.25 ") == 1234.25)
        #expect(ScrollCapture.parse("0.0") == 0)
    }

    @Test("三種「答不出來」都是 nil，不是 0")
    func rejectsEngineFailures() {
        // ObjC 側的三個固定字串，加上 JS 的兩個非數字。
        #expect(ScrollCapture.parse("(頁面未就緒)") == nil)
        #expect(ScrollCapture.parse("(逾時)") == nil)
        #expect(ScrollCapture.parse("__ERR__not a function") == nil)
        #expect(ScrollCapture.parse("__ERR__12 is not a function") == nil)
        #expect(ScrollCapture.parse("undefined") == nil)
        #expect(ScrollCapture.parse("NaN") == nil)
        #expect(ScrollCapture.parse("") == nil)
        #expect(ScrollCapture.parse(nil) == nil)
        #expect(ScrollCapture.parse("   ") == nil)
    }

    @Test("infinity 與負數都是 nil")
    func rejectsNonFiniteAndNegative() {
        // `scrollTo(0, Infinity)` 在 JS 裡是合法的 —— 它會捲到最底。
        // 若解析器收下 `inf`，我們會「成功」地把頁面捲到一個錯的地方。
        #expect(ScrollCapture.parse("inf") == nil)
        #expect(ScrollCapture.parse("Infinity") == nil)
        #expect(ScrollCapture.parse("-inf") == nil)
        #expect(ScrollCapture.parse("-1") == nil)
        #expect(ScrollCapture.parse("-0.5") == nil)
        // 對照：`0` 是合法的（頂部），不是「沒有值」。
        #expect(ScrollCapture.parse("0") == 0)
    }

    @Test("超出上限的數字是 nil，上限本身可以")
    func rejectsAbsurdValues() {
        #expect(ScrollCapture.parse("10000000") == ScrollCapture.maxY)
        #expect(ScrollCapture.parse("10000001") == nil)
        #expect(ScrollCapture.parse("1e21") == nil)
    }

    // MARK: - 產生

    @Test("還原用的 JS 用 POSIX 小數點")
    func scriptUsesPosixDecimal() {
        // 這裡刻意用一個「小數點在不同地區會變成逗號」的值：`window.scrollTo`
        // 拿到 `1234,50` 會是兩個參數（第二個被當成 undefined），
        // 於是「還原 1234.5」變成「捲到不變」。
        #expect(ScrollCapture.script(toY: 3000) == "window.scrollTo(0, 3000.00)")
        #expect(ScrollCapture.script(toY: 1234.5) == "window.scrollTo(0, 1234.50)")
    }

    @Test("負數與 0 一律寫 0")
    func scriptClampsNonPositive() {
        #expect(ScrollCapture.script(toY: 0) == "window.scrollTo(0, 0)")
        #expect(ScrollCapture.script(toY: -50) == "window.scrollTo(0, 0)")
        #expect(ScrollCapture.script(toY: .nan) == "window.scrollTo(0, 0)")
        #expect(ScrollCapture.script(toY: -.infinity) == "window.scrollTo(0, 0)")
    }

    @Test("超過上限的值被夾住")
    func scriptClampsHuge() {
        #expect(ScrollCapture.script(toY: 1e9) == "window.scrollTo(0, 10000000.00)")
    }

    // MARK: - 判準

    @Test("2px 之內算還原成功，超過就不算")
    func restoreTolerance() {
        #expect(ScrollCapture.isRestored(target: 3000, actual: 3000))
        #expect(ScrollCapture.isRestored(target: 3000, actual: 3001.9))
        #expect(ScrollCapture.isRestored(target: 3000, actual: 2998.1))
        #expect(!ScrollCapture.isRestored(target: 3000, actual: 3002.5))
        // 讀不到不是「對」。這一條是最容易寫錯的：`nil` 與「剛好等於」在
        // 一個 `==` 之下可能都被當成通過。
        #expect(!ScrollCapture.isRestored(target: 3000, actual: nil))
        #expect(!ScrollCapture.isRestored(target: nil, actual: 3000))
        #expect(!ScrollCapture.isRestored(target: nil, actual: nil))
    }
}
