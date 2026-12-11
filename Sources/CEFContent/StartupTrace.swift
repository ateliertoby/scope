import Darwin
import Foundation

/// 啟動時間線。只印不收集，`SCOPE_STARTUP_TRACE=1` 時才生效。
/// 原點是 `proc_pidinfo` 的進程啟動時間而不是 `boot()`，才會包含 dyld 載入 framework 的時間。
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

    public static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["SCOPE_STARTUP_TRACE"] != nil
    }

    private static var entries: [Entry] = []
    private static var reported = false

    /// 未啟用時是 no-op。
    public static func mark(_ marker: Marker) {
        guard isEnabled, !reported else { return }
        let elapsed = Date().timeIntervalSince(processStart)
        entries.append(Entry(marker: marker, elapsed: elapsed))

        // 逐條即時輸出：app 在啟動途中崩掉時仍然看得到走到哪一步。
        print("[startup] \(pad(marker.rawValue)) \(ms(elapsed))")

        if marker == .firstLoadEnd {
            report()
        }
    }

    /// 第一次載入完成時自動呼叫，也可以由外部提早呼叫。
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

    /// 進程啟動時間（含 dyld）。取不到時退回第一次讀取這個 property 的時間。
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

    /// 以字元數計，不以顯示寬度。
    private static func pad(_ text: String) -> String {
        let width = 22
        let count = text.count
        return count >= width ? text : text + String(repeating: " ", count: width - count)
    }
}
