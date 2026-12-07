import CoreGraphics

/// 停靠在錨點視窗（終端機／IDE）的哪一邊（M6 M2）。
public enum DockSide: String, Sendable, Codable, Equatable {
    case auto, right, left
}

public struct DockPlacement: Sendable, Equatable {
    public let frame: CGRect
    /// 實際停靠的一邊（不會是 `.auto`）。
    public let side: DockSide
    /// 錨點旁邊放不下，只好蓋在它上面。
    public let overlapped: Bool

    public init(frame: CGRect, side: DockSide, overlapped: Bool) {
        self.frame = frame
        self.side = side
        self.overlapped = overlapped
    }
}

/// 「Scope 放在終端機旁邊」的純幾何（除 `quartzToAppKit` 的輸入外全是 AppKit 座標）。
public enum WindowDockPlanner {

    /// Quartz（左上原點，y 向下）→ AppKit（左下原點，y 向上）。
    /// 兩個座標系都以**主螢幕**為準，所以外接螢幕也是用主螢幕的高度。
    public static func quartzToAppKit(_ quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: quartzRect.origin.x,
               y: primaryScreenHeight - quartzRect.origin.y - quartzRect.size.height,
               width: quartzRect.size.width,
               height: quartzRect.size.height)
    }

    public static func plan(anchor: CGRect, visibleScreen: CGRect, preferredWidth: CGFloat,
                            gap: CGFloat = 8, side: DockSide = .auto) -> DockPlacement {
        let minW = ViewportWindowSizing.minimumWidth
        let minH = ViewportWindowSizing.minimumHeight
        let desiredW = min(max(preferredWidth, minW), visibleScreen.width)

        // 上緣對齊錨點，高度跟著錨點。
        let height = min(max(anchor.height, minH), visibleScreen.height)
        let y = min(max(anchor.maxY - height, visibleScreen.minY), visibleScreen.maxY - height)

        let rightSpace = visibleScreen.maxX - (anchor.maxX + gap)
        let leftSpace = (anchor.minX - gap) - visibleScreen.minX

        func right(_ width: CGFloat) -> DockPlacement {
            DockPlacement(frame: CGRect(x: anchor.maxX + gap, y: y, width: width, height: height),
                          side: .right, overlapped: false)
        }
        func left(_ width: CGFloat) -> DockPlacement {
            DockPlacement(frame: CGRect(x: anchor.minX - gap - width, y: y, width: width, height: height),
                          side: .left, overlapped: false)
        }

        // 先求原寬放得下，再求縮窄放得下，最後才蓋上去。
        if side != .left, rightSpace >= desiredW { return right(desiredW) }
        if side != .right, leftSpace >= desiredW { return left(desiredW) }
        if side != .left, rightSpace >= minW { return right(rightSpace) }
        if side != .right, leftSpace >= minW { return left(leftSpace) }

        let x = side == .left ? visibleScreen.minX : visibleScreen.maxX - desiredW
        return DockPlacement(frame: CGRect(x: x, y: y, width: desiredW, height: height),
                             side: side == .left ? .left : .right, overlapped: true)
    }
}
