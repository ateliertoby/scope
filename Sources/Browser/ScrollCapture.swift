import Foundation

/// 讀取與還原主 frame 的捲動位置。回程是字串，`inf`、錯誤訊息與逾時都要當成未知。
public enum ScrollCapture {

    /// 取兩位小數（CSS px），避免浮點尾巴。
    public static let readExpression = "Math.round(window.scrollY * 100) / 100"

    /// 可接受的最大值（CSS px），用來擋住 `inf` 與明顯壞掉的值。
    public static let maxY: Double = 10_000_000

    /// `nil` = 不知道（不是 0）。
    public static func parse(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 引擎「答不出來」時回的字串。
        guard !trimmed.hasPrefix("__ERR__"),
              !trimmed.hasPrefix("(頁面未就緒)"),
              !trimmed.hasPrefix("(逾時)") else { return nil }

        guard let value = Double(trimmed),
              value.isFinite,
              value >= 0,
              value <= maxY else { return nil }
        return value
    }

    /// 非有限值或 `y <= 0` 一律捲到頂部。
    public static func script(toY y: Double) -> String {
        guard y.isFinite, y > 0 else { return "window.scrollTo(0, 0)" }
        let clamped = min(y, maxY)
        return String(format: "window.scrollTo(0, %.2f)",
                      locale: Locale(identifier: "en_US_POSIX"), clamped)
    }

    /// 持續回報位置的監聽器：⌘Q 先關 browser 才寫會話，那時已經問不到引擎。
    /// 每 300ms 最多回報一次，值沒變不送。格式 `SCOPE:0:<value>`（token 0 保留給非請求的回報）。
    /// 只涵蓋主 frame，不包括內層 `overflow:auto` 容器。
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

    /// 還原的容差（CSS px）。`isRestored` 遇到 `nil`（未知）回 `false`。
    public static let tolerance: Double = 2

    public static func isRestored(target: Double?, actual: Double?) -> Bool {
        guard let target, let actual else { return false }
        return abs(target - actual) <= tolerance
    }
}
