import Foundation

/// 休眠記憶體預算的算術與判定。
///
/// 判定用 `B − C`（休眠時 − 關掉那些分頁之後）：`B − A` 會混入造訪網站本身的成本（快取、TLS）。
/// `C` 較晚量、快取仍在上升，`B − C` 會略為低估，所以 PASS 要求加上漂移的最壞情況也達標。
public enum G5Budget {

    /// 全部休眠分頁合計的額外記憶體門檻。
    public static let totalLimit: Int64 = 30 * 1024 * 1024

    public static let perTabLimit: Int64 = 3 * 1024 * 1024

    /// 硬失敗線：達到就代表休眠沒有真的釋放引擎。
    public static let hardFailLimit: Int64 = 60 * 1024 * 1024

    public struct Measurement: Sendable, Equatable {
        /// A：只有 1 個分頁，**未去過**其餘網站。最早量。
        public let freshSingleTab: UInt64
        /// B：1 個 active ＋ N 個 hibernated。
        public let hibernated: UInt64
        /// C：把 N 個關掉之後，只剩 1 個分頁。最晚量。
        public let closedSingleTab: UInt64
        /// C 相位之內的首尾差（正數 = 仍在上升）。
        public let driftBytes: Int64

        public let hibernatedTabs: Int
        public let expectedHibernatedTabs: Int
        public let activeIsEngine: Bool
        public let tabCount: Int
        public let expectedTabCount: Int

        /// N 張 snapshot 全部解碼留在記憶體的大小。只作對照，不是判定門檻。
        public let decodedBytesIfHeld: UInt64

        public init(freshSingleTab: UInt64,
                    hibernated: UInt64,
                    closedSingleTab: UInt64,
                    driftBytes: Int64,
                    hibernatedTabs: Int,
                    expectedHibernatedTabs: Int,
                    activeIsEngine: Bool,
                    tabCount: Int,
                    expectedTabCount: Int,
                    decodedBytesIfHeld: UInt64) {
            self.freshSingleTab = freshSingleTab
            self.hibernated = hibernated
            self.closedSingleTab = closedSingleTab
            self.driftBytes = driftBytes
            self.hibernatedTabs = hibernatedTabs
            self.expectedHibernatedTabs = expectedHibernatedTabs
            self.activeIsEngine = activeIsEngine
            self.tabCount = tabCount
            self.expectedTabCount = expectedTabCount
            self.decodedBytesIfHeld = decodedBytesIfHeld
        }

        /// 判定用的差值：`B − C`。
        public var extra: Int64 { Int64(hibernated) - Int64(closedSingleTab) }

        /// `B − A`：造訪網站本身的成本，**不是**休眠的成本。
        public var visitCost: Int64 { Int64(hibernated) - Int64(freshSingleTab) }

        /// 把 C 相位內的漂移全部算進休眠的成本。
        public var worstCase: Int64 { extra + max(0, driftBytes) }

        /// 單位是 bytes；沒有休眠分頁時是 `NaN`。
        public var perTab: Double {
            hibernatedTabs > 0 ? Double(extra) / Double(hibernatedTabs) : .nan
        }

        public var perTabMegabytes: Double { perTab / 1_048_576 }

        /// 額外記憶體佔「全部解碼」的比例；接近 0 代表沒有把圖留在記憶體。
        public var decodedFraction: Double? {
            guard decodedBytesIfHeld > 0 else { return nil }
            return Double(extra) / Double(decodedBytesIfHeld)
        }
    }

    public enum Verdict: Sendable, Equatable {
        /// 前提不成立，**不可以**當成 PASS。
        case premiseFailed(String)
        case pass(extra: Int64)
        /// 量到的數字達標，但漂移令最壞情況超標。
        case inconclusive(extra: Int64, worstCase: Int64)
        case belowTarget(extra: Int64)
        case fail(extra: Int64)
    }

    public static func judge(_ m: Measurement) -> Verdict {
        // 前提缺一，差值就不是休眠的額外成本。
        if m.expectedHibernatedTabs <= 0 {
            return .premiseFailed("期望 0 個休眠分頁 —— 這個量法沒有定義")
        }
        if m.tabCount != m.expectedTabCount {
            return .premiseFailed("分頁數 \(m.tabCount)，期望 \(m.expectedTabCount)")
        }
        if m.hibernatedTabs < m.expectedHibernatedTabs {
            return .premiseFailed("只有 \(m.hibernatedTabs) 個休眠，期望 \(m.expectedHibernatedTabs)")
        }
        if !m.activeIsEngine {
            return .premiseFailed("前台分頁不是引擎（那 1 個 active 的基準量錯了）")
        }
        if m.closedSingleTab == 0 {
            return .premiseFailed("沒有第三相位 —— 分不出「去到九個站的快取」與「九個休眠分頁」")
        }

        // 負的差值是量測噪音，仍然算 PASS。
        if m.worstCase < totalLimit {
            return .pass(extra: m.extra)
        }
        if m.extra < totalLimit {
            return .inconclusive(extra: m.extra, worstCase: m.worstCase)
        }
        if m.extra >= hardFailLimit {
            return .fail(extra: m.extra)
        }
        return .belowTarget(extra: m.extra)
    }

    public static func summary(_ m: Measurement, verdict: Verdict) -> String {
        func mb(_ bytes: Int64) -> String {
            String(format: "%+.1fMB", Double(bytes) / 1_048_576)
        }
        switch verdict {
        case .premiseFailed(let why):
            return "前提失敗：\(why)"
        case .pass(let extra):
            return "PASS：額外 \(mb(extra))（每個 "
                + String(format: "%.2fMB", m.perTabMegabytes)
                + "；去過九個站本身的成本 \(mb(m.visitCost))，與休眠無關）"
        case .inconclusive(let extra, let worstCase):
            return "無法判定：量到 \(mb(extra))，但 C 相位內的漂移令最壞情況 "
                + "\(mb(worstCase)) —— 不當 PASS"
        case .belowTarget(let extra):
            return "未達標：額外 \(mb(extra))（門檻 30MB）"
        case .fail(let extra):
            return "FAIL：額外 \(mb(extra))（> 60MB，代表休眠只關了畫面）"
        }
    }
}
