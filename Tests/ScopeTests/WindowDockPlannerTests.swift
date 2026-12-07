import CoreGraphics
import Testing

@testable import Browser

@Suite("M6 M2 WindowDockPlanner")
struct WindowDockPlannerTests {

    /// 1440×900 的螢幕，上有選單列、下有 Dock。
    static let screen = CGRect(x: 0, y: 50, width: 1440, height: 825)

    private func plan(_ anchor: CGRect, width: CGFloat = 500, side: DockSide = .auto,
                      screen: CGRect = screen) -> DockPlacement {
        WindowDockPlanner.plan(anchor: anchor, visibleScreen: screen, preferredWidth: width, side: side)
    }

    @Test("quartzToAppKit：主螢幕與外接螢幕（上方、左方、下方）")
    func quartz() {
        func convert(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            WindowDockPlanner.quartzToAppKit(CGRect(x: x, y: y, width: 800, height: 600),
                                             primaryScreenHeight: 900)
        }
        #expect(convert(0, 0) == CGRect(x: 0, y: 300, width: 800, height: 600))
        #expect(convert(100, 300) == CGRect(x: 100, y: 0, width: 800, height: 600))
        // 主螢幕上方的外接螢幕：Quartz y 是負的。
        #expect(convert(0, -1000) == CGRect(x: 0, y: 1300, width: 800, height: 600))
        #expect(convert(-1920, 25) == CGRect(x: -1920, y: 275, width: 800, height: 600))
        // 下方的外接螢幕：AppKit y 是負的。
        #expect(convert(0, 900) == CGRect(x: 0, y: -600, width: 800, height: 600))
    }

    @Test("右邊放得下：靠右、8pt 間距、同高同頂")
    func right() {
        let result = plan(CGRect(x: 100, y: 100, width: 700, height: 600))
        #expect(result == DockPlacement(frame: CGRect(x: 808, y: 100, width: 500, height: 600),
                                        side: .right, overlapped: false))
    }

    @Test("剛好放得下（等號）不縮不移")
    func exactFit() {
        let result = plan(CGRect(x: 0, y: 100, width: 932, height: 600))
        #expect(result.side == .right)
        #expect(result.frame.width == 500)
        #expect(result.frame.maxX == 1440)
    }

    @Test("右邊放不下、左邊放得下：靠左")
    func leftFallback() {
        let result = plan(CGRect(x: 640, y: 100, width: 800, height: 600))
        #expect(result == DockPlacement(frame: CGRect(x: 132, y: 100, width: 500, height: 600),
                                        side: .left, overlapped: false))
    }

    @Test("兩邊都不夠原寬但夠 360：縮窄，右邊優先")
    func shrink() {
        let right = plan(CGRect(x: 0, y: 100, width: 1032, height: 600))
        #expect(right == DockPlacement(frame: CGRect(x: 1040, y: 100, width: 400, height: 600),
                                       side: .right, overlapped: false))
        let left = plan(CGRect(x: 408, y: 100, width: 1032, height: 600))
        #expect(left == DockPlacement(frame: CGRect(x: 0, y: 100, width: 400, height: 600),
                                      side: .left, overlapped: false))
    }

    @Test("原寬的左邊優先於縮窄的右邊")
    func fullLeftBeatsShrunkRight() {
        let wide = CGRect(x: 0, y: 0, width: 2000, height: 900)
        let result = plan(CGRect(x: 600, y: 100, width: 992, height: 600), screen: wide)
        #expect(result.side == .left)
        #expect(result.frame.width == 500)
    }

    @Test("錨點佔滿螢幕：蓋在右邊（指定 left 則左邊）")
    func overlay() {
        #expect(plan(Self.screen) == DockPlacement(frame: CGRect(x: 940, y: 50, width: 500, height: 825),
                                                   side: .right, overlapped: true))
        let left = plan(Self.screen, side: .left)
        #expect(left.side == .left && left.overlapped)
        #expect(left.frame.minX == 0)
    }

    @Test("指定一邊：另一邊再闊也不去")
    func explicitSide() {
        let centered = CGRect(x: 520, y: 100, width: 400, height: 600)
        #expect(plan(centered, side: .left).frame == CGRect(x: 12, y: 100, width: 500, height: 600))
        #expect(plan(centered, side: .right).frame == CGRect(x: 928, y: 100, width: 500, height: 600))

        let flushRight = plan(CGRect(x: 740, y: 100, width: 700, height: 600), side: .right)
        #expect(flushRight.side == .right && flushRight.overlapped)
        let flushLeft = plan(CGRect(x: 0, y: 100, width: 700, height: 600), side: .left)
        #expect(flushLeft.side == .left && flushLeft.overlapped)
    }

    @Test("寬度夾在 360 與螢幕寬之間")
    func widthClamp() {
        #expect(plan(CGRect(x: 0, y: 100, width: 700, height: 600), width: 100).frame.width == 360)
        let huge = plan(CGRect(x: 0, y: 100, width: 1440, height: 600), width: 9000)
        #expect(huge.frame.width == 1440)
        #expect(huge.overlapped)
    }

    @Test("垂直：太矮撐到 420、貼底不出界、太高／出頂夾回 visibleFrame")
    func vertical() {
        // 矮的錨點：上緣對齊，向下長。
        let short = plan(CGRect(x: 0, y: 500, width: 600, height: 250)).frame
        #expect(short.height == 420)
        #expect(short.maxY == 750)
        // 矮而且貼底：向上推。
        let bottom = plan(CGRect(x: 0, y: 60, width: 600, height: 250)).frame
        #expect(bottom.minY == 50)
        #expect(bottom.height == 420)
        // 錨點伸出上緣與比螢幕高。
        let top = plan(CGRect(x: 0, y: 500, width: 600, height: 600)).frame
        #expect(top.maxY == Self.screen.maxY)
        #expect(top.height == 600)
        let tall = plan(CGRect(x: 0, y: -100, width: 600, height: 2000)).frame
        #expect(tall.minY == 50)
        #expect(tall.height == 825)
    }

    @Test("負座標的外接螢幕")
    func secondaryScreen() {
        let screen = CGRect(x: -1920, y: -200, width: 1920, height: 1055)
        let result = plan(CGRect(x: -1900, y: 0, width: 800, height: 700), screen: screen)
        #expect(result.frame == CGRect(x: -1092, y: 0, width: 500, height: 700))
        #expect(screen.contains(result.frame))
    }
}
