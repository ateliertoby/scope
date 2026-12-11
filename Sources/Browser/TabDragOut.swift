import Foundation

public enum TabDragOutDecision: Equatable, Sendable {
    /// 附帶原因，寫進日誌用。
    case ignore(String)

    case newWindow(URL)
}

/// tab 拖出成新視窗的判定。CEF 的 browser 不能重新掛到另一個視窗，所以「拖出」是
/// 新視窗開同一個網址、再關掉原分頁：back/forward 歷史與頁面狀態**會失去**。
public enum TabDragOut {

    /// 視窗邊界的容差（pt），避免在標題列邊緣放手被當成拖出視窗。
    public static let windowSlop: CGFloat = 8

    /// - Parameters:
    ///   - screenPoint: 放手的螢幕座標（原點在左下，與 `window.frame` 一致）。
    ///   - windowFrames: **所有**可見的 Scope 視窗，不是只有來源那一個。
    ///   - dropAccepted: 拖放是否已被某個目標接受（例如分頁列內部排序）。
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
