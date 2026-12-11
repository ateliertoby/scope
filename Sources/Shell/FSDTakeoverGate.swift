import Foundation

/// FSD 接管的兩段式確認：第一下 `arm`，時限之內再來一下才接管。時限由第一下的來源決定。
///
/// 純狀態，沒有計時器；畫面復原由 `BrowserWindowController` 排程。綁住分頁：A 分頁的第一下不可以確認 B 分頁的接管。
/// `Esc` 與工具列按鈕共用同一個狀態，可以互相確認。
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
    /// 單調時鐘（秒），不受系統時間調整影響。
    private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// 剛好到時限仍然算。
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
