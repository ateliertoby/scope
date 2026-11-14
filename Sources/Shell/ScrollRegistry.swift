import Browser
import Foundation

/// 每個分頁「現在的捲動位置」。
///
/// 為甚麼要一個獨立型別，而不是沿用 `FrameCache` 裡面那一格（C4）：
/// C6 之後同一個數字有**兩個來源**，而它們的語義不同。
///
/// 1. **頁面自己回報**（C6 新增）：頁面裡有一個節流的 `scroll` 監聽器，
///    停手之後 300ms 內一定會回報最後那個位置。它令「⌘Q 那一刻的位置」
///    在**引擎已經關掉之後**仍然存在 —— 這一點是關鍵：`terminate()` 會
///    先關 browser，`applicationWillTerminate` 才寫會話，那時問引擎是問不到的。
/// 2. **離開前台時強制讀一次**（C4）：那一刻要與截圖同一個瞬間，所以不能用
///    最多 300ms 舊的回報值。
///
/// 兩個來源寫同一格，**後到的為準**。這不是偷懶：兩者的時間差最多 300ms，
/// 而「後到」在同一個主執行緒上是可觀察的次序。真正的風險（一個在前的讀取
/// 較遲回來而蓋掉新的值）存在，但它的後果是「位置差 300ms 的捲動距離」，
/// 遠小於「回到頂部」。
///
/// **讀不到與 0 是兩件事**：`nil` 代表不知道（沒有回報、強制讀取失敗），
/// 0 代表在頂部。寫進資料庫時 `nil` 會變成 0（schema 是 `NOT NULL`），
/// 但休眠時 `nil` 會原樣傳下去 —— `HibernatedState.scrollY` 的註解寫明了
/// 那兩者不可以合併。
@MainActor
final class ScrollRegistry {

    /// 最近一次已知的位置。
    private var values: [UUID: Double] = [:]

    /// 還原／喚醒**進行中**的目標位置。
    ///
    /// 為甚麼需要這一格（C7 回歸量到）：還原的頁面在載入途中會回報 0
    /// （它就在頂部），而會話自動寫入每 5 秒一次。機器忙的時候頁面可以
    /// 載入 **16 秒**（實測），於是自動寫入把 0 寫進資料庫，把使用者記得的
    /// 位置抹掉 —— 如果 app 在還原完成前結束，下一次啟動就回到頂部。
    ///
    /// 所以在「我們已經知道要去哪裡、但還沒到」這段時間，目標優先於回報。
    /// 一旦 `endRestore`（捲動已套用或已放手），回報重新話事 —— 否則
    /// 使用者在還原之後自己捲走，我們會永遠寫一個過時的位置。
    private var restoreTargets: [UUID: Double] = [:]

    /// 強制讀取的 generation。快速連按 ⌘1 ⌘2 會令同一個分頁在第一次回覆
    /// 之前再讀一次，兩次回覆的次序決定你記住哪一個位置。
    private var generations: [UUID: Int] = [:]

    /// 診斷用的計數。分得開「頁面從來沒有回報」與「回報了但解析失敗」——
    /// 兩者在畫面上都是「回到頂部」。
    private(set) var reportCount = 0
    private(set) var reportMisses = 0
    private(set) var forcedCount = 0
    private(set) var forcedMisses = 0
    private(set) var supersededCount = 0

    // MARK: - 頁面回報

    /// 頁面回報了一次位置。`raw` 是引擎回來的原始字串 —— 解析留在這裡，
    /// 因為它與 `ScrollCapture.parse` 是同一把尺（拒絕 `inf`／負數／三句人話）。
    ///
    /// 解析失敗**不清掉舊值**：一個壞掉的回報不應該令一個已知的位置消失，
    /// 而「清掉」的後果是休眠時失去位置、還原時回到頂部。這與強制讀取
    /// 那一邊的規則不同（那邊失敗代表「這一刻真的讀不到」），差別寫在
    /// `completeCapture`。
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
            // 這一刻真的讀不到：**清掉**。留著上一個值會被當成「還原之後
            // 位置是對的」，而那是一個我們沒有證據支持的宣稱。
            forcedMisses += 1
            values[id] = nil
        }
    }

    // MARK: - 還原進行中的目標

    /// 開始一次還原：由現在到 `endRestore` 之間，這一格優先於頁面回報。
    func beginRestore(_ target: Double, for id: UUID) {
        restoreTargets[id] = target
    }

    /// 還原已套用（或者放手）。之後回報重新話事。
    func endRestore(for id: UUID) {
        restoreTargets.removeValue(forKey: id)
    }

    var restoringCount: Int { restoreTargets.count }

    // MARK: - 讀取

    /// 現在這個分頁在哪。`nil` = 不知道。
    func value(for id: UUID) -> Double? { restoreTargets[id] ?? values[id] }

    /// 取走（休眠時用）：位置會被寫進 `HibernatedState`，同一個值不應該
    /// 再從這裡被讀第二次（否則「休眠之後 registry 仍然記著」會令人以為
    /// 那個分頁仍然活著）。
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

    /// 診斷用：一句話講清楚現在知道幾個、其中幾個是 0。
    var summary: String {
        let zeros = values.values.filter { $0 == 0 }.count
        return "已知 \(values.count) 個（其中 \(zeros) 個在頂部）、還原中 \(restoreTargets.count)、"
            + "回報 \(reportCount)（失敗 \(reportMisses)）"
            + "、強制 \(forcedCount)（失敗 \(forcedMisses)）、被取代 \(supersededCount)"
    }
}
