import Content
import CoreGraphics
import Foundation

/// 視口機型（M6 M1）。rawValue 是對外（CLI／bridge）的名字。
public enum ViewportPreset: String, Sendable, Codable, Equatable, CaseIterable {
    case desktop
    case iphone
    case iphoneSE = "iphone-se"
    case pixel
    case ipad
    case custom

    public var displayName: String {
        switch self {
        case .desktop: return "Desktop"
        case .iphone: return "iPhone 16"
        case .iphoneSE: return "iPhone SE"
        case .pixel: return "Pixel 9"
        case .ipad: return "iPad"
        case .custom: return "Custom"
        }
    }
}

/// 一個分頁的視口設定。純資料：怎樣套用到引擎是 `ContentSurface` 的事，
/// 視窗怎樣跟著變是 `ViewportWindowSizing` 的事。
public struct ViewportProfile: Sendable, Codable, Equatable {

    public let preset: ViewportPreset
    /// 未旋轉的寬／高（CSS px）。桌面是 0。旋轉後的值用 `effectiveWidth`／`effectiveHeight`。
    public let width: Int
    public let height: Int
    public let deviceScaleFactor: Double
    public let isMobile: Bool
    public let isLandscape: Bool
    /// 空字串 = 不覆寫，用引擎自己的 UA。
    public let userAgent: String
    public let touchEnabled: Bool

    public init(preset: ViewportPreset, width: Int, height: Int, deviceScaleFactor: Double,
                isMobile: Bool, isLandscape: Bool, userAgent: String, touchEnabled: Bool) {
        self.preset = preset
        self.width = width
        self.height = height
        self.deviceScaleFactor = deviceScaleFactor
        self.isMobile = isMobile
        self.isLandscape = isLandscape
        self.userAgent = userAgent
        self.touchEnabled = touchEnabled
    }

    // MARK: - 建立

    public static let desktop = ViewportProfile(
        preset: .desktop, width: 0, height: 0, deviceScaleFactor: 0,
        isMobile: false, isLandscape: false, userAgent: "", touchEnabled: false)

    public static let dimensionRange = 320...2560
    public static let scaleRange = 1.0...4.0

    private enum UserAgents {
        static let iphone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
        static let ipad = "Mozilla/5.0 (iPad; CPU OS 18_5 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
        /// Chrome 版本與 vendor/cef 的 Chromium 同一個主版本。
        static let pixel = "Mozilla/5.0 (Linux; Android 15; Pixel 9) "
            + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Mobile Safari/537.36"
    }

    /// `.custom` 沒有自己的尺寸，用 iPhone 的尺寸起步；要指定尺寸用 `custom(width:height:)`。
    public static func preset(_ preset: ViewportPreset, landscape: Bool = false) -> ViewportProfile {
        func mobile(_ width: Int, _ height: Int, _ scale: Double, _ userAgent: String) -> ViewportProfile {
            ViewportProfile(preset: preset, width: width, height: height, deviceScaleFactor: scale,
                            isMobile: true, isLandscape: landscape,
                            userAgent: userAgent, touchEnabled: true)
        }
        switch preset {
        case .desktop: return .desktop
        case .iphone, .custom: return mobile(393, 852, 3.0, UserAgents.iphone)
        case .iphoneSE: return mobile(375, 667, 2.0, UserAgents.iphone)
        case .pixel: return mobile(412, 915, 2.625, UserAgents.pixel)
        case .ipad: return mobile(768, 1024, 2.0, UserAgents.ipad)
        }
    }

    /// 超出範圍（或 scale 是 NaN）回 nil。
    public static func custom(width: Int, height: Int, scale: Double = 2.0,
                              mobile: Bool = true, landscape: Bool = false) -> ViewportProfile? {
        guard dimensionRange.contains(width), dimensionRange.contains(height),
              scaleRange.contains(scale) else { return nil }
        return ViewportProfile(preset: .custom, width: width, height: height, deviceScaleFactor: scale,
                               isMobile: mobile, isLandscape: landscape,
                               userAgent: mobile ? UserAgents.iphone : "", touchEnabled: mobile)
    }

    /// `desktop`／`mobile`（= iphone）／機型名／`WxH`。不分大小寫；認不出回 nil。
    public static func parse(_ raw: String, landscape: Bool = false) -> ViewportProfile? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name == "mobile" { return .preset(.iphone, landscape: landscape) }
        // 單寫 "custom" 沒有尺寸，不算一個答案。
        if let known = ViewportPreset(rawValue: name), known != .custom {
            return .preset(known, landscape: landscape)
        }
        let parts = name.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else { return nil }
        return .custom(width: width, height: height, landscape: landscape)
    }

    // MARK: - 讀取

    public var isDesktop: Bool { preset == .desktop }
    public var effectiveWidth: Int { isLandscape ? height : width }
    public var effectiveHeight: Int { isLandscape ? width : height }

    public var label: String {
        isDesktop ? "desktop" : "\(preset.displayName) (\(shortLabel))"
    }

    public var shortLabel: String {
        isDesktop ? "desktop" : "\(effectiveWidth)×\(effectiveHeight)"
    }

    /// 桌面沒有方向，原樣返回。
    public func toggledLandscape() -> ViewportProfile {
        guard !isDesktop else { return self }
        return ViewportProfile(preset: preset, width: width, height: height,
                               deviceScaleFactor: deviceScaleFactor, isMobile: isMobile,
                               isLandscape: !isLandscape, userAgent: userAgent,
                               touchEnabled: touchEnabled)
    }

    /// 給內容層的模擬參數（已旋轉）。桌面 = `nil` = 不模擬。
    public var emulation: ViewportEmulation? {
        guard !isDesktop else { return nil }
        return ViewportEmulation(width: effectiveWidth, height: effectiveHeight,
                                 deviceScaleFactor: deviceScaleFactor, isMobile: isMobile,
                                 userAgent: userAgent, touchEnabled: touchEnabled)
    }
}

/// 「視窗包住手機視口」的純幾何（AppKit 座標：左下原點）。
public enum ViewportWindowSizing {

    public static let minimumWidth: CGFloat = 360
    public static let minimumHeight: CGFloat = 420

    /// - Parameters:
    ///   - chromeHeight: titlebar + 分頁列 + 工具列。
    ///   - anchorLeftEdge: `true` 固定左緣。`false` 目前同樣固定左上角（M6 規格如此），
    ///     留給 M2 的停靠決定其他錨點。
    public static func targetWindowFrame(current: CGRect, visibleScreen: CGRect,
                                         chromeHeight: CGFloat, viewport: ViewportProfile,
                                         anchorLeftEdge: Bool) -> CGRect {
        let width = min(max(CGFloat(viewport.effectiveWidth), minimumWidth), visibleScreen.width)
        let height = max(min(CGFloat(viewport.effectiveHeight) + chromeHeight, visibleScreen.height),
                         minimumHeight)
        // 先夾左／下，再夾右／上：螢幕比最小高度還矮時，保住上緣（紅綠燈與工具列）。
        let x = max(min(current.minX, visibleScreen.maxX - width), visibleScreen.minX)
        let y = min(max(current.maxY - height, visibleScreen.minY), visibleScreen.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
