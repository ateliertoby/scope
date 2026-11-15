import Foundation

/// G5 的算術與判定。**純函數**：沒有進程、沒有時鐘、沒有 AppKit。
///
/// 為甚麼要把它抽出來：G5 的門檻（< 30MB）只有在「有沒有一個量法能分辨
/// 29MB 與 31MB」的前提下才有意義，而真機上一次量測要三十幾分鐘。把判定
/// 抽成純函數之後，「30–60MB 算未達標」、「漂移令上界超標」、「前提不成立」
/// 這些分支可以在毫秒內全部走過一次 —— 否則它們永遠是未測過的程式碼，而
/// 它們的症狀是「報了一個很漂亮的數字」。
///
/// ## 量法：為甚麼基準是「關掉之後」而不是「未去過」
///
/// 計劃 §4 寫的是 `（1 active + 9 hibernated）−（只有 1 active）`。第一次
/// 演練就證明這條算式**答錯問題**（見 `docs/plans/M3.md` C8 發現 1）：
///
/// ```
/// A 只有 1 個分頁、未去過其餘九個   284.7MB
/// B 1 active + 9 hibernated         448.3MB
/// C 關掉那九個之後                  447.3MB
/// ```
///
/// `B − A = +163.6MB`，但 `B − C = +1.0MB`。那 162MB 不是休眠的成本，是
/// **去過九個真實網站本身的成本**（共享網絡快取、TLS session、主進程為
/// 九個站建的簿記）—— 把那九個分頁關掉之後它仍然在。用 `B − A` 判 G5，會
/// 得出一條「休眠只關了畫面」的 FAIL，而真相是九個休眠分頁總共只佔 1MB。
///
/// 所以三個相位都要，而且**判定用 `B − C`**。`A` 的角色是揭穿上述算式：
/// 它的數字照樣報出來，名字叫「去過九個站本身的成本（與休眠無關）」。
///
/// 殘留偏差：`C` 比 `B` 晚十幾分鐘，快取仍在緩慢上升，所以 `B − C` 會
/// **略為低估**。這一點用 `driftBytes`（C 相位內的首尾差）處理：判定時
/// 把整段漂移加回去當最壞情況，`PASS` 要求**最壞情況**也在 30MB 之內。
public enum G5Budget {

    /// G5 的門檻：10 個休眠分頁的額外記憶體 < 30MB。
    public static let totalLimit: Int64 = 30 * 1024 * 1024

    /// 每個休眠分頁的預算（§4 的表：< 3MB）。
    public static let perTabLimit: Int64 = 3 * 1024 * 1024

    /// §8.2 的硬失敗線：超過就代表「休眠只關了畫面」。
    public static let hardFailLimit: Int64 = 60 * 1024 * 1024

    public struct Measurement: Sendable, Equatable {
        /// A：只有 1 個分頁，**未去過**其餘九個。最早量。
        public let freshSingleTab: UInt64
        /// B：1 個 active ＋ N 個 hibernated。
        public let hibernated: UInt64
        /// C：把 N 個關掉之後，只剩 1 個分頁。最晚量。
        public let closedSingleTab: UInt64
        /// C 相位之內的首尾差（正數 = 這段時間還在上升）。
        public let driftBytes: Int64

        public let hibernatedTabs: Int
        public let expectedHibernatedTabs: Int
        public let activeIsEngine: Bool
        public let tabCount: Int
        public let expectedTabCount: Int

        /// 那 N 張 snapshot **如果全部解碼留在記憶體**會佔幾多。只用來做
        /// 「有沒有偷偷把圖留住」的比例對照（D10），不是判定門檻。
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

        /// **判定的那一條**：`B − C`。同樣去過那九個站、同樣的快取，
        /// 唯一的分別是有沒有那九個休眠分頁。
        public var extra: Int64 { Int64(hibernated) - Int64(closedSingleTab) }

        /// `B − A`：去過九個站本身的成本（網絡快取、TLS、簿記）。
        /// **不是**休眠的成本，但一定要報 —— 它正是計劃那條算式會誤讀的東西。
        public var visitCost: Int64 { Int64(hibernated) - Int64(freshSingleTab) }

        /// 最壞情況：把 C 相位內的漂移全部算進休眠的成本。
        public var worstCase: Int64 { extra + max(0, driftBytes) }

        /// 每個休眠分頁的額外成本（位元組）。
        public var perTab: Double {
            hibernatedTabs > 0 ? Double(extra) / Double(hibernatedTabs) : .nan
        }

        public var perTabMegabytes: Double { perTab / 1_048_576 }

        /// 實際量到的額外記憶體，佔「全部解碼」的幾成。全部解碼是 126MB
        /// 的話，0.01 就代表我們真的沒有留圖。
        public var decodedFraction: Double? {
            guard decodedBytesIfHeld > 0 else { return nil }
            return Double(extra) / Double(decodedBytesIfHeld)
        }
    }

    public enum Verdict: Sendable, Equatable {
        /// 前提不成立 —— **不可以**當成 PASS（空集合對照）。
        case premiseFailed(String)
        case pass(extra: Int64)
        /// 量到的數字達標，但漂移令最壞情況超標：**不報 PASS**。
        case inconclusive(extra: Int64, worstCase: Int64)
        case belowTarget(extra: Int64)
        case fail(extra: Int64)
    }

    public static func judge(_ m: Measurement) -> Verdict {
        // 前提。次序有意義：先確認「有 N 個真的休眠了」，再確認「前台仍然
        // 是引擎」，最後確認「C 相位真的量到東西」。三者缺一，差值就不是
        // 「休眠的額外成本」。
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

        // 差值為負是合法的量測結果，不是錯誤：它代表九個休眠分頁的總量
        // 小於兩個相位之間的量測噪音。照實報，仍然算 PASS。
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

    /// 一句話講清楚判定（報告與 log 都讀這一句）。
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
