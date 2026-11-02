import Darwin
import Foundation

/// 啟動時間線。
///
/// 為什麼要有這個：SPEC 寫了「冷啟動 → 首頁可見 < 900ms」，但那個數字一直沒有
/// 真正的量測來源。用耳機聽、用眼睛看都不準，而且分不出「慢在 dlopen」還是
/// 「慢在 renderer」。
///
/// 時間原點用 `proc_pidinfo(PROC_PIDTBSDINFO)` 的 `pbi_start_tvsec/usec`，
/// **不是** `boot()` 的第一行 —— 後者漏掉 dyld 載入與 `main` 之前的時間，
/// 而 CEF 的 framework 有 341MB，那一段正是最可疑的地方（實測 `dlopen`
/// 冷啟 297ms、暖啟 37ms）。
///
/// 只印不收集，`SCOPE_STARTUP_TRACE=1` 時才生效。
@MainActor
public enum StartupTrace {

    public enum Marker: String, CaseIterable {
        case engineReady = "引擎初始化完成"
        case messageLoop = "訊息泵啟動"
        case windowVisible = "視窗可見"
        case firstLoadEnd = "首頁載入完成"
    }

    private struct Entry {
        let marker: Marker
        let elapsed: TimeInterval
    }

    /// 使用者要的是「冷啟到首頁可見」，所以最後一個里程碑單獨標示。
    public static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["SCOPE_STARTUP_TRACE"] != nil
    }

    private static var entries: [Entry] = []
    private static var reported = false

    /// 標記一個里程碑。未啟用時是 no-op，所以在產品路徑上可以安心呼叫。
    public static func mark(_ marker: Marker) {
        guard isEnabled, !reported else { return }
        let elapsed = Date().timeIntervalSince(processStart)
        entries.append(Entry(marker: marker, elapsed: elapsed))

        // 逐條即時輸出：如果 app 在啟動途中崩掉，仍然看得到走到哪一步。
        // （診斷輸出被 block-buffered 吞掉過一次，這裡靠 `setvbuf` 解決，
        //   `boot()` 已經設了 unbuffered。）
        print("[startup] \(pad(marker.rawValue)) \(ms(elapsed))")

        if marker == .firstLoadEnd {
            report()
        }
    }

    /// 印出總表。第一次載入完成時自動呼叫，也可以由外部提早呼叫。
    public static func report() {
        guard isEnabled, !reported, !entries.isEmpty else { return }
        reported = true
        guard let last = entries.last else { return }

        print("")
        print("== 啟動時間線（自進程啟動，含 dyld）==")
        var previous: TimeInterval = 0
        for entry in entries {
            let delta = entry.elapsed - previous
            print("  \(pad(entry.marker.rawValue)) \(ms(entry.elapsed))"
                  + "   （+\(ms(delta))）")
            previous = entry.elapsed
        }
        print("  \(pad("合計：進程啟動 → 首頁載入完成")) \(ms(last.elapsed))")
        print("")
    }

    /// 進程真正的啟動時間（含 dyld）。取不到時退回「第一次呼叫這個 property」。
    private static let processStart: Date = {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return Date() }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                    + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }()

    private static func ms(_ interval: TimeInterval) -> String {
        String(format: "%6.0f ms", interval * 1000)
    }

    /// 中文標籤寬度不一，用固定欄寬對齊（以字元數計，不以顯示寬度）。
    private static func pad(_ text: String) -> String {
        let width = 22
        let count = text.count
        return count >= width ? text : text + String(repeating: " ", count: width - count)
    }
}
