import Foundation

/// 把一個分頁拖出視窗之後應該怎樣。
public enum TabDragOutDecision: Equatable, Sendable {
    /// 不做任何事。附帶原因，因為「拖出去沒有反應」是最常見的誤判，
    /// 而日誌裡只有一句「沒做」的話，查的人還是要重跑一次。
    case ignore(String)

    /// 開一個新視窗載入這個網址，然後關掉原本那個分頁。
    case newWindow(URL)
}

/// tab 拖出成新視窗的判定。
///
/// **CEF 的硬限制**：browser 綁在建立時的 `CefWindowInfo`（`SetAsChild` 到某個
/// NSView），不能把同一個 browser 重新掛到另一個視窗。所以「拖出」一定是
/// 「新視窗開同一個網址，再關掉原分頁」—— back/forward 歷史與頁面狀態
/// （滾動位置、表單內容）**會失去**。UI 上不可以假裝保留了歷史。
///
/// 這個判定抽成純函數的理由：它要同時處理四個容易互相掩蓋的情況
/// （拖回視窗內、拖到別的 Scope 視窗、拖到螢幕外、按 ESC 取消），
/// 留在 `draggingSession(_:endedAt:operation:)` 裡面就只能靠人手拖。
public enum TabDragOut {

    /// 視窗邊界的容差。
    ///
    /// 拖曳結束時的座標是**螢幕座標**，而視窗邊緣常常正好貼著螢幕邊；
    /// 沒有容差的話「放手在標題列正上方兩點」會被當成「拖出視窗」。
    public static let windowSlop: CGFloat = 8

    /// - Parameters:
    ///   - screenPoint: 放手的螢幕座標（Cocoa 的原點在左下，與 `window.frame` 一致）。
    ///   - windowFrames: **所有**可見的 Scope 視窗（不是只有來源那一個）。
    ///     少放一個，就會出現「拖到另一個 Scope 視窗也會開第三個視窗」。
    ///   - url: 被拖的分頁網址。
    ///   - dropAccepted: 這一下拖放是否已經被某個目標接受（例如分頁列內部排序）。
    ///   - cancelled: 這次是取消（使用者按了 ESC）而不是放手。
    public static func decide(screenPoint: CGPoint,
                              windowFrames: [CGRect],
                              url: URL?,
                              dropAccepted: Bool,
                              cancelled: Bool) -> TabDragOutDecision {
        if cancelled {
            return .ignore("取消拖曳（ESC）")
        }
        if dropAccepted {
            return .ignore("拖放已被接受（分頁排序）")
        }
        guard let url, OpenURLPolicy.accepts(url) else {
            return .ignore("沒有可開啟的網址")
        }

        let slop = windowSlop
        for frame in windowFrames where frame.insetBy(dx: -slop, dy: -slop).contains(screenPoint) {
            return .ignore("放手在視窗內")
        }
        return .newWindow(url)
    }
}
