import AppKit
import Content
import Testing

@testable import Browser
@testable import Shell

@Suite("M6 M1 視口")
struct ViewportProfileTests {

    @Test("parse：機型名", arguments: [
        ("desktop", ViewportPreset.desktop), ("mobile", .iphone), ("iphone", .iphone),
        ("iphone-se", .iphoneSE), ("pixel", .pixel), ("ipad", .ipad), (" iPhone\n", .iphone),
    ])
    func parseNames(raw: String, expected: ViewportPreset) {
        #expect(ViewportProfile.parse(raw) == .preset(expected))
    }

    @Test("parse：WxH")
    func parseDimensions() throws {
        let profile = try #require(ViewportProfile.parse("390x844", landscape: true))
        #expect(profile.preset == .custom)
        #expect((profile.width, profile.height) == (390, 844))
        #expect((profile.effectiveWidth, profile.effectiveHeight) == (844, 390))
    }

    @Test("parse：認不出的一律 nil", arguments: [
        "", "custom", "iphonese", "390", "390x", "x844", "390x844x2", "-390x844", "319x844", "390x2561",
    ])
    func parseRejects(raw: String) {
        #expect(ViewportProfile.parse(raw) == nil)
    }

    @Test("機型的尺寸與倍率", arguments: [
        (ViewportPreset.iphone, 393, 852, 3.0), (.iphoneSE, 375, 667, 2.0),
        (.pixel, 412, 915, 2.625), (.ipad, 768, 1024, 2.0),
    ])
    func presets(preset: ViewportPreset, width: Int, height: Int, scale: Double) {
        let profile = ViewportProfile.preset(preset)
        #expect((profile.width, profile.height) == (width, height))
        #expect(profile.deviceScaleFactor == scale)
        #expect(profile.isMobile && profile.touchEnabled && !profile.isDesktop)
        #expect(!profile.userAgent.isEmpty)
    }

    @Test("UA 對應平台；桌面不覆寫、不模擬")
    func userAgents() {
        #expect(ViewportProfile.preset(.iphone).userAgent.contains("iPhone"))
        #expect(ViewportProfile.preset(.pixel).userAgent.contains("Android"))
        #expect(ViewportProfile.preset(.ipad).userAgent.contains("iPad"))
        #expect(ViewportProfile.preset(.desktop, landscape: true) == .desktop)
        #expect(ViewportProfile.desktop.userAgent.isEmpty)
        #expect(ViewportProfile.desktop.emulation == nil)
    }

    @Test("custom：範圍")
    func customBounds() {
        #expect(ViewportProfile.custom(width: 320, height: 2560, scale: 1) != nil)
        #expect(ViewportProfile.custom(width: 2560, height: 320, scale: 4) != nil)
        #expect(ViewportProfile.custom(width: 319, height: 800) == nil)
        #expect(ViewportProfile.custom(width: 400, height: 2561) == nil)
        #expect(ViewportProfile.custom(width: 400, height: 800, scale: 0.9) == nil)
        #expect(ViewportProfile.custom(width: 400, height: 800, scale: 4.1) == nil)
        #expect(ViewportProfile.custom(width: 400, height: 800, scale: .nan) == nil)
        let desktopLike = ViewportProfile.custom(width: 1280, height: 800, mobile: false)
        #expect(desktopLike?.touchEnabled == false)
        #expect(desktopLike?.userAgent == "")
    }

    @Test("旋轉、標籤與模擬參數")
    func rotation() {
        let portrait = ViewportProfile.preset(.iphone)
        #expect(portrait.label == "iPhone 16 (393×852)")
        #expect(portrait.shortLabel == "393×852")
        let landscape = portrait.toggledLandscape()
        #expect(landscape == .preset(.iphone, landscape: true))
        #expect(landscape.shortLabel == "852×393")
        #expect(landscape.emulation?.width == 852)
        #expect(landscape.emulation?.height == 393)
        #expect(landscape.toggledLandscape() == portrait)
        #expect(ViewportProfile.desktop.toggledLandscape() == .desktop)
        #expect(ViewportProfile.desktop.label == "desktop")
    }

    // MARK: - 視窗幾何

    private func frame(_ current: CGRect, screen: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1200),
                       _ viewport: ViewportProfile = .preset(.iphone), anchorLeft: Bool = true) -> CGRect {
        ViewportWindowSizing.targetWindowFrame(current: current, visibleScreen: screen, chromeHeight: 100,
                                               viewport: viewport, anchorLeftEdge: anchorLeft)
    }

    @Test("放得下：固定左上角", arguments: [true, false])
    func fitsNormally(anchorLeft: Bool) {
        let current = CGRect(x: 200, y: 200, width: 1180, height: 900)
        #expect(frame(current, anchorLeft: anchorLeft) == CGRect(x: 200, y: 148, width: 393, height: 952))
    }

    @Test("視口比螢幕高：高度夾到螢幕")
    func clampsTall() {
        let screen = CGRect(x: 0, y: 50, width: 1440, height: 800)
        let result = frame(CGRect(x: 100, y: 100, width: 1000, height: 700), screen: screen, .preset(.ipad))
        #expect(result == CGRect(x: 100, y: 50, width: 768, height: 800))
    }

    @Test("部分在螢幕外：夾回來（含副螢幕的負座標）")
    func clampsOffScreen() {
        let screen = CGRect(x: -1920, y: 0, width: 1920, height: 1200)
        #expect(screen.contains(frame(CGRect(x: -2500, y: -900, width: 1000, height: 700), screen: screen)))
        #expect(screen.contains(frame(CGRect(x: -50, y: 900, width: 1000, height: 700), screen: screen)))
    }

    @Test("最小寬高；寬度不超過螢幕")
    func sizeLimits() {
        let current = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let small = frame(current, ViewportProfile.custom(width: 320, height: 320)!)
        #expect(small.size == CGSize(width: 360, height: 420))
        let wide = frame(current, ViewportProfile.custom(width: 2560, height: 800)!)
        #expect(wide.width == 1920)
    }
}

@Suite("M6 M1 視口 UI")
@MainActor
struct ViewportShellTests {

    private func makeToolbar(width: CGFloat) -> NavigationToolbarView {
        let toolbar = NavigationToolbarView(omnibox: OmniboxView())
        toolbar.frame = NSRect(x: 0, y: 0, width: width, height: NavigationToolbarView.height)
        toolbar.layoutSubtreeIfNeeded()
        return toolbar
    }

    @Test("工具列：窄視窗不重疊，網址欄夠寬", arguments: [360, 375, 393, 400, 479, 480, 1180] as [CGFloat])
    func compactLayout(width: CGFloat) {
        let toolbar = makeToolbar(width: width)
        #expect(toolbar.omnibox.frame.width >= 140)
        let controls = toolbar.subviews.filter { ($0 is NSButton || $0 is OmniboxView) && !$0.isHidden }
        #expect(controls.count == (width < 400 ? 7 : 8))
        for (i, a) in controls.enumerated() {
            #expect(toolbar.bounds.contains(a.frame))
            for b in controls.dropFirst(i + 1) {
                #expect(!a.frame.intersects(b.frame), "\(a.frame) 與 \(b.frame) 重疊")
            }
        }
    }

    @Test("工具列：由窄變寬，「下一頁」要回來")
    func forwardButtonReturns() {
        // M7：沒有錯誤時錯誤徽章也是隱藏的按鈕，所以只看「下一頁」本身。
        func hiddenForward(_ toolbar: NavigationToolbarView) -> Int {
            toolbar.subviews.filter { $0 is NSButton && $0.isHidden && $0.accessibilityLabel() == "下一頁" }.count
        }
        let toolbar = makeToolbar(width: 375)
        #expect(hiddenForward(toolbar) == 1)
        toolbar.setFrameSize(NSSize(width: 800, height: NavigationToolbarView.height))
        toolbar.needsLayout = true
        toolbar.layoutSubtreeIfNeeded()
        #expect(hiddenForward(toolbar) == 0)
    }

    @Test("工具列：視口按鈕狀態與機型選單")
    func viewportButton() throws {
        let toolbar = makeToolbar(width: 800)
        #expect(toolbar.debugViewportButtonState.isActive == false)
        #expect(toolbar.debugViewportButtonState.toolTip == NavigationToolbarView.viewportToolTip)

        toolbar.update(canGoBack: false, canGoForward: false, isLoading: false, isPinModeActive: false,
                       isObservationVisible: false, viewport: .preset(.pixel, landscape: true))
        #expect(toolbar.debugViewportButtonState.isActive)
        #expect(toolbar.debugViewportButtonState.toolTip?.contains("Pixel 9 (915×412)") == true)

        let menu = NSMenu()
        toolbar.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) ==
                ["桌面版", "iPhone 16", "iPhone SE", "Pixel 9", "iPad", "", "旋轉為直向"])
        #expect(menu.items.filter { $0.state == .on }.map(\.title) == ["Pixel 9"])

        var chosen: ViewportProfile?
        var rotated = 0
        toolbar.onSelectViewportPreset = { chosen = $0 }
        toolbar.onToggleViewportLandscape = { rotated += 1 }
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 6)
        #expect(chosen == .preset(.iphone, landscape: true))
        #expect(rotated == 1)
    }

    @Test("視窗：手機 → 換機型 → 桌面，還原原本的 frame；按鈕跟著分頁走")
    func windowRoundTrip() throws {
        // secondary：不碰會話資料庫，也不寫視窗 frame 的 autosave。
        let controller = BrowserWindowController(mode: .secondary)
        let window = try #require(controller.window)
        let root = try #require(window.contentView as? BrowserRootView)
        controller.openNewTab()
        let tab = try #require(controller.debugActiveTab)
        let original = window.frame
        #expect(window.minSize.width == 360)

        controller.toggleMobileViewport(nil)
        #expect(tab.viewport == .preset(.iphone))
        #expect(root.toolbar.debugViewportButtonState.isActive)
        // 沒有螢幕（CI）時視窗不動，只驗狀態。
        if NSScreen.main != nil { #expect(window.frame.width == 393) }

        controller.applyViewport(.preset(.iphoneSE), to: tab)
        controller.openNewTab()
        #expect(!root.toolbar.debugViewportButtonState.isActive)
        controller.previousTab(nil)
        #expect(root.toolbar.debugViewportButtonState.isActive)

        controller.toggleMobileViewport(nil)
        #expect(tab.viewport == .desktop)
        #expect(window.frame == original)

        // 記得上一次的機型。
        controller.toggleMobileViewport(nil)
        #expect(tab.viewport == .preset(.iphoneSE))
    }

    @Test("選單：⌥⌘M 在「檢視」，指向 toggleMobileViewport")
    func menuShortcut() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        MainMenu.install(into: NSApp)
        let view = try #require(NSApp.mainMenu?.items.first { $0.submenu?.title == "檢視" }?.submenu)
        let item = try #require(view.items.first {
            $0.action == #selector(BrowserWindowController.toggleMobileViewport(_:))
        })
        #expect(item.keyEquivalent == "m")
        #expect(item.keyEquivalentModifierMask == [.command, .option])
    }
}
