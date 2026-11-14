import Foundation

/// 讀取與還原主 frame 的捲動位置。
///
/// 為甚麼要一個獨立的型別而不是兩行字串內插：
///
/// 1. **解析要拒絕假答案。** 回程是 `String(值)` 經過 `console.log`，所以
///    「引擎未就緒」「JS 拋錯」「逾時」都會變成**字串**回來。若直接
///    `Double(raw)`，`Double("(逾時)")` 是 nil（好），但 `Double("inf")` 是
///    `+infinity`（不好：`scrollTo(0, inf)` 在 JS 裡是一個合法的呼叫，
///    會把頁面捲到最底，而我們會以為自己還原了位置）。
/// 2. **格式要固定。** `String(3000.0)` 是 `"3000.0"`，`String(3000)` 是
///    `"3000"`，而 `String(1e7)` 是 `"10000000.0"` 但 `String(1e21)` 是
///    `"1e+21"` —— 那個 `e` 在 `window.scrollTo` 裡仍然是合法的，可是
///    我們的解析器（`Double(_:)`）也收，於是「很大」與「壞掉」分不開。
///    所以輸出用 `%.2f`（POSIX 小數點），輸入限 0…1e7。
public enum ScrollCapture {

    /// 讀 `window.scrollY`。
    ///
    /// 乘 100 再取整：兩個小數位足夠（CSS px），而且令回程字串穩定 ——
    /// 否則 `3000.0000000000005` 這種浮點尾巴會令「差 < 2px」的斷言
    /// 看起來很寬鬆，實際上是在原諒一個我們自己造出來的誤差。
    public static let readExpression = "Math.round(window.scrollY * 100) / 100"

    /// 可接受的最大值（CSS px）。比任何真實頁面都大，但仍然是一個有限的數 ——
    /// 它的用途是「把 `inf` 與明顯壞掉的值擋在門外」，不是量度頁面長度。
    public static let maxY: Double = 10_000_000

    /// 把引擎回來的字串變成一個可以信的數字。`nil` = 不知道（不是 0）。
    public static func parse(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 引擎的三種「答不出來」。字串本身是給人看的，所以這裡逐個認，
        // 而不是靠「不是數字就不是答案」—— `__ERR__` 後面可能跟著數字的
        // 錯誤訊息，而那種情況我們要的是「不知道」，不是半個答案。
        guard !trimmed.hasPrefix("__ERR__"),
              !trimmed.hasPrefix("(頁面未就緒)"),
              !trimmed.hasPrefix("(逾時)") else { return nil }

        guard let value = Double(trimmed),
              value.isFinite,
              value >= 0,
              value <= maxY else { return nil }
        return value
    }

    /// 還原用的 JS。`y <= 0` 一律寫 0（負數在 `scrollTo` 是合法的，
    /// 但「負的捲動位置」只可能來自一個壞掉的值）。
    public static func script(toY y: Double) -> String {
        guard y.isFinite, y > 0 else { return "window.scrollTo(0, 0)" }
        let clamped = min(y, maxY)
        return String(format: "window.scrollTo(0, %.2f)",
                      locale: Locale(identifier: "en_US_POSIX"), clamped)
    }

    /// 頁面裡那個「持續回報位置」的監聽器（M3 C6）。
    ///
    /// 為甚麼要它：⌘Q 的次序是「先關 browser，才寫會話」（`ScopeApplication.terminate`
    /// → `CEFEngine.closeAllBrowsers()` → `applicationWillTerminate`）。寫入那一刻
    /// 引擎已經不在了，所以「問引擎現在在哪」在 ⌘Q 這一條路上**永遠問不到**。
    /// 唯一可行的方法是它自己一直說，我們一直記。
    ///
    /// 節流：第一個 `scroll` 事件起一個 300ms 的計時器，期間不再排；
    /// 連續捲動時每 300ms 回報一次，停手之後 300ms 內一定有一次最終回報。
    /// 回報值沒變就不送 —— 一個靜止的頁面不應該每 300ms 說一次「我在 0」。
    ///
    /// 格式 `SCOPE:0:<value>`：token 0 是保留給「非請求的回報」（`probeJavaScript`
    /// 的 token 由 1 起），payload 直接就是 `Math.round(y*100)/100`。
    ///
    /// **限制**：只有主 frame（`window`）的捲動。內層 `overflow:auto` 容器
    /// 不在此限 —— 與 C4 的還原限制是同一個。
    public static let watchExpression = """
    (function(){
      if (window.__scopeScrollWatch) { return 'scroll:already'; }
      window.__scopeScrollWatch = 1;
      var last = -1, timer = 0;
      function report() {
        var y = Math.round(window.scrollY * 100) / 100;
        if (y === last) { return; }
        last = y;
        console.log('SCOPE:0:' + String(y));
      }
      window.addEventListener('scroll', function () {
        if (timer) { return; }
        timer = setTimeout(function () { timer = 0; report(); }, 300);
      }, { passive: true });
      return 'scroll:installed';
    })()
    """

    /// 「還原得對不對」的判準。`nil` = 不知道（讀不到），不是「對」。
    ///
    /// 2px 是計劃寫死的：小於一個行高，也小於一次滾輪刻度。
    public static let tolerance: Double = 2

    public static func isRestored(target: Double?, actual: Double?) -> Bool {
        guard let target, let actual else { return false }
        return abs(target - actual) <= tolerance
    }
}
