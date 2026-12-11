import Browser
import Foundation

/// 每個分頁現在的捲動位置。兩個來源寫同一格，**後到的為準**：
///
/// 1. **頁面自己回報**（節流）：⌘Q 時引擎已關，只有這個值可用。
/// 2. **離開前台時強制讀一次**：要與截圖同一個瞬間。
///
/// **`nil`（不知道）與 0（頂部）是兩件事**，不可以合併。
@MainActor
final class ScrollRegistry {

    private var values: [UUID: Double] = [:]

    /// 還原**進行中**的目標位置，優先於頁面回報。
    /// 載入途中頁面會回報 0，沒有這一格，自動寫入就會把記得的位置抹掉。
    private var restoreTargets: [UUID: Double] = [:]

    /// 強制讀取的 generation，較舊的回覆不可以蓋掉較新的。
    private var generations: [UUID: Int] = [:]

    /// 診斷用：分得開「沒有回報」與「解析失敗」。
    private(set) var reportCount = 0
    private(set) var reportMisses = 0
    private(set) var forcedCount = 0
    private(set) var forcedMisses = 0
    private(set) var supersededCount = 0

    // MARK: - 頁面回報

    /// 解析失敗**不清掉舊值**（與 `completeCapture` 不同）。
    func noteReport(_ raw: String, for id: UUID) {
        reportCount += 1
        guard let value = ScrollCapture.parse(raw) else {
            reportMisses += 1
            return
        }
        values[id] = value
    }

    // MARK: - 強制讀取（離開前台時）

    func beginCapture(for id: UUID) -> Int {
        let generation = (generations[id] ?? 0) + 1
        generations[id] = generation
        forcedCount += 1
        return generation
    }

    func completeCapture(_ raw: String?, generation: Int, for id: UUID) {
        guard generations[id] == generation else {
            supersededCount += 1
            return
        }
        if let value = ScrollCapture.parse(raw) {
            values[id] = value
        } else {
            // 這一刻真的讀不到：**清掉**，不沿用沒有根據的舊值。
            forcedMisses += 1
            values[id] = nil
        }
    }

    // MARK: - 還原進行中的目標

    /// 到 `endRestore` 為止，目標優先於頁面回報。
    func beginRestore(_ target: Double, for id: UUID) {
        restoreTargets[id] = target
    }

    /// 還原已套用或放手，之後以頁面回報為準。
    func endRestore(for id: UUID) {
        restoreTargets.removeValue(forKey: id)
    }

    var restoringCount: Int { restoreTargets.count }

    // MARK: - 讀取

    /// `nil` = 不知道。
    func value(for id: UUID) -> Double? { restoreTargets[id] ?? values[id] }

    /// 休眠時取走；位置之後住在 `HibernatedState`。
    func take(for id: UUID) -> Double? {
        generations[id] = nil
        let target = restoreTargets.removeValue(forKey: id)
        let reported = values.removeValue(forKey: id)
        return target ?? reported
    }

    func discard(for id: UUID) {
        values.removeValue(forKey: id)
        generations.removeValue(forKey: id)
        restoreTargets.removeValue(forKey: id)
    }

    var summary: String {
        let zeros = values.values.filter { $0 == 0 }.count
        return "已知 \(values.count) 個（其中 \(zeros) 個在頂部）、還原中 \(restoreTargets.count)、"
            + "回報 \(reportCount)（失敗 \(reportMisses)）"
            + "、強制 \(forcedCount)（失敗 \(forcedMisses)）、被取代 \(supersededCount)"
    }
}
