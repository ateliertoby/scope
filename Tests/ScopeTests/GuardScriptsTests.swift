import Foundation
import Testing

@testable import Browser

/// 兩個要問頁面的守衛：JS 的表達式與回覆的解析（M3 C5）。
///
/// 這一層之所以值得單獨測：真機上「頁面回了一句看不懂的話」與「頁面回
/// 0」在 log 上長得很像，而兩者的後果相反 —— 前者休眠下去可能丟掉一段
/// 正在播的影片。
struct GuardScriptsTests {

    // MARK: - 媒體

    @Test func 沒有東西在播是安全() {
        #expect(GuardScripts.parseMedia("playing:0") == .safe)
    }

    @Test func 有一個在播是不安全() {
        #expect(GuardScripts.parseMedia("playing:1") == .unsafe)
        #expect(GuardScripts.parseMedia("playing:7") == .unsafe)
    }

    @Test func 媒體回覆前後有空白也讀得懂() {
        // `console.log` 的 payload 是我們自己拼的，但引擎回程的字串誰也
        // 不保證沒有換行（`String(x)` 不會有，而防禦不花錢）。
        #expect(GuardScripts.parseMedia("  playing:2\n") == .unsafe)
        #expect(GuardScripts.parseMedia("\tplaying:0 ") == .safe)
    }

    @Test func 頁面沒有回話就是未知不是安全() {
        // 三種「答不出來」都要落地成 `.unknown`：
        // nil（逾時／browser 已關）、空字串、引擎的三句人話。
        #expect(GuardScripts.parseMedia(nil) == .unknown)
        #expect(GuardScripts.parseMedia("") == .unknown)
        #expect(GuardScripts.parseMedia("   ") == .unknown)
        #expect(GuardScripts.parseMedia("(頁面未就緒)") == .unknown)
        #expect(GuardScripts.parseMedia("(逾時)") == .unknown)
        #expect(GuardScripts.parseMedia("__ERR__document is not defined") == .unknown)
    }

    @Test func 前綴不對就是未知() {
        // 真的會發生：同一頁的 console.log 被頁面自己印的東西蓋掉，
        // 或者我們的 token 對上了別人的訊息。
        #expect(GuardScripts.parseMedia("form:0") == .unknown)
        #expect(GuardScripts.parseMedia("playing") == .unknown)
        #expect(GuardScripts.parseMedia("playing:") == .unknown)
        #expect(GuardScripts.parseMedia("0") == .unknown)
    }

    @Test func 數字形狀不對就是未知() {
        #expect(GuardScripts.parseMedia("playing:-1") == .unknown)
        #expect(GuardScripts.parseMedia("playing:1.5") == .unknown)
        #expect(GuardScripts.parseMedia("playing:2abc") == .unknown)
        #expect(GuardScripts.parseMedia("playing:+2") == .unknown)
        // `NaN`／`Infinity`：`String(NaN)` 是 "NaN"，不是數字。
        #expect(GuardScripts.parseMedia("playing:NaN") == .unknown)
        #expect(GuardScripts.parseMedia("playing:Infinity") == .unknown)
    }

    @Test func 大數字讀得懂() {
        // 一個頁面有 3 位數的 media 元素很奇怪，但那是「不安全」，不是
        // 「看不懂」—— 把它當未知會令同一個分頁永遠不休眠，而我們其實
        // 知道答案。
        #expect(GuardScripts.parseMedia("playing:128") == .unsafe)
    }

    // MARK: - 表單

    @Test func 沒有改過欄位是安全() {
        #expect(GuardScripts.parseForm("form:0") == .safe)
    }

    @Test func 有欄位被改過是不安全() {
        #expect(GuardScripts.parseForm("form:1") == .unsafe)
    }

    @Test func 表單與媒體的回覆不可以互認() {
        // 兩段 JS 用的是同一個 console.log 通道，所以「回覆屬於哪一條問題」
        // 只靠前綴。前綴寫錯就會把「有 3 個影片在播」讀成「有 3 個欄位
        // 被改過」—— 兩者都是 unsafe，所以測試要驗的是**另一個方向**：
        // 把 form 的回覆交給媒體那一支，必須是 unknown 而不是 safe。
        #expect(GuardScripts.parseMedia("form:0") == .unknown)
        #expect(GuardScripts.parseForm("playing:0") == .unknown)
    }

    // MARK: - 表達式本身

    @Test func 兩段表達式都是單一表達式而且有回傳前綴() {
        // `probeJavaScript` 會把它包成 `String(<expr>)`，所以它必須是
        // **一個表達式**（IIFE），不可以是幾句 statement。
        for (expression, prefix) in [(GuardScripts.mediaExpression, "playing:"),
                                     (GuardScripts.formExpression, "form:")] {
            let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(trimmed.hasPrefix("(function()"), "必須是 IIFE：\(trimmed.prefix(20))")
            #expect(trimmed.hasSuffix(")()"), "IIFE 要立即執行")
            #expect(expression.contains("return '\(prefix)'"), "回傳要帶前綴 \(prefix)")
        }
    }

    @Test func 表單那一段會裝監聽器() {
        // 這是它與「純查詢」的分別，也是它唯一有副作用的地方。
        #expect(GuardScripts.formExpression.contains("addEventListener('input'"))
        #expect(GuardScripts.formExpression.contains("addEventListener('change'"))
        // 每一個文件只裝一次：探測每 30 秒跑一次，重複裝就會令同一個輸入
        // 被標記多次（現在不痛，但那個旗標日後會有人拿去做別的事）。
        #expect(GuardScripts.formExpression.contains("__scopeFormWatch"))
    }

    @Test func 媒體那一段不碰靜音的影片() {
        // 靜音的循環背景影片如果也算「在播」，推廣頁永遠不會休眠。
        #expect(GuardScripts.mediaExpression.contains("!m.muted"))
    }

    @Test func 兩段都不可以包含Swift的字串插值殘留() {
        // 這裡的 `\(` 會被 Swift 當成插值。寫錯的話編譯就fail，但先擋一次
        // 是因為「編譯得過但內容被吃掉」更難發現（例如 `\(` 後面接的是
        // 一個不存在的變數，編譯器會報錯；接的是有效的名字就會悄悄換掉）。
        #expect(!GuardScripts.mediaExpression.contains("\\("))
        #expect(!GuardScripts.formExpression.contains("\\("))
    }
}
