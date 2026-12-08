import Foundation

/// FSD 接管的兩段式確認：第一下 `arm`，時限之內再來一下才接管。
///
/// 純狀態，沒有計時器（時鐘可注入，測試不用等）；畫面上的自動復原由
/// `BrowserWindowController` 排程。綁住分頁：在 A 分頁按的第一下，不可以確認 B 分頁的接管。
///
/// `Esc` 與工具列按鈕共用同一個狀態：按了 `Esc` 之後按鈕變橙色寫著「再按一次」，
/// 那一下點擊就要真的有效。時限由第一下的來源決定。
struct FSDTakeoverGate {

    enum Source {
        case escape
        case toolbar

        var timeout: TimeInterval {
            switch self {
            case .escape: return 1.0
            case .toolbar: return 1.5
            }
        }
    }

    private var armed: (tabID: UUID, deadline: TimeInterval)?
    /// 單調時鐘（秒）：不受系統時間調整影響。
    private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// 已按第一下、未過時限（剛好到時限仍然算）。
    func isArmed(for tabID: UUID) -> Bool {
        guard let armed, armed.tabID == tabID else { return false }
        return now() <= armed.deadline
    }

    mutating func arm(_ source: Source, for tabID: UUID) {
        armed = (tabID, now() + source.timeout)
    }

    mutating func disarm() {
        armed = nil
    }
}
