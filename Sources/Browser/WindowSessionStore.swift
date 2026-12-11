import CoreGraphics
import Foundation

// 多視窗恢復（「重新開啟所有視窗」）。
//
// `session.db` 只記 primary 的分頁（schema 沒有視窗這一維，見 `WindowManager` 檔頭），
// 所以 secondary 視窗與各視窗的 frame 另外放在旁邊的 `windows.json`。

public struct WindowFrameSnapshot: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
    }

    /// 夾進其中一個螢幕的可視範圍：重疊最多的優先；完全不重疊（外接螢幕拔掉了）
    /// 就用第一個。沒有螢幕、或 frame 本身不合理時回 nil。
    public func clamped(to visibleFrames: [CGRect]) -> CGRect? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        func overlap(_ screen: CGRect) -> CGFloat {
            let common = screen.intersection(rect)
            return common.isNull ? 0 : common.width * common.height
        }
        guard var best = visibleFrames.first else { return nil }
        for screen in visibleFrames.dropFirst() where overlap(screen) > overlap(best) { best = screen }

        let w = min(max(rect.width, ViewportWindowSizing.minimumWidth), best.width)
        let h = min(max(rect.height, ViewportWindowSizing.minimumHeight), best.height)
        return CGRect(x: min(max(rect.minX, best.minX), best.maxX - w),
                      y: min(max(rect.minY, best.minY), best.maxY - h),
                      width: w, height: h)
    }
}

public struct WindowTabSnapshot: Codable, Sendable, Equatable {
    public let url: String
    public let title: String
    public let scrollY: Double
    public let isActive: Bool

    public init(url: String, title: String, scrollY: Double, isActive: Bool) {
        self.url = url
        self.title = title
        self.scrollY = scrollY
        self.isActive = isActive
    }
}

public struct SecondaryWindowSnapshot: Codable, Sendable, Equatable {
    public let frame: WindowFrameSnapshot
    public let tabs: [WindowTabSnapshot]

    public init(frame: WindowFrameSnapshot, tabs: [WindowTabSnapshot]) {
        self.frame = frame
        self.tabs = tabs
    }

    public init(frame: WindowFrameSnapshot, session: SessionSnapshot) {
        self.init(frame: frame, tabs: SessionSnapshot.sanitized(session.tabs).map {
            WindowTabSnapshot(url: $0.url.absoluteString, title: $0.title,
                              scrollY: $0.scrollY, isActive: $0.isActive)
        })
    }

    /// 要建哪些分頁、哪一個真的載入。與 primary 走同一個信任邊界
    /// （`SessionSnapshot.sanitized`）：檔案可能被手改過。
    public var restorePlan: [SessionRestore.PlanEntry] {
        SessionRestore.plan(for: SessionSnapshot(tabs: tabs.compactMap { tab in
            URL(string: tab.url).map {
                SessionTab(url: $0, title: tab.title, isActive: tab.isActive, scrollY: tab.scrollY)
            }
        }))
    }
}

public struct WindowSessionSnapshot: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    /// 恢復時的視窗上限（理由同 `SessionSnapshot.maxTabs`：壞檔不可以令 app 開不起來）。
    public static let maxSecondaryWindows = 20

    public var version: Int = WindowSessionSnapshot.currentVersion
    public var primaryFrame: WindowFrameSnapshot?
    public var secondaryWindows: [SecondaryWindowSnapshot]

    public init(version: Int = WindowSessionSnapshot.currentVersion,
                primaryFrame: WindowFrameSnapshot? = nil,
                secondaryWindows: [SecondaryWindowSnapshot] = []) {
        self.version = version
        self.primaryFrame = primaryFrame
        self.secondaryWindows = secondaryWindows
    }
}

public struct WindowSessionStore: Sendable {

    public static let fileName = "windows.json"

    public let url: URL

    /// 預設：`~/Library/Application Support/Scope/Default/windows.json`。
    public static func defaultURL() -> URL {
        sibling(of: SessionStore.defaultURL())
    }

    /// 與某個 `session.db` 同一個目錄。診斷用 `SCOPE_SESSION_PATH` 搬走會話時，
    /// 視窗清單要跟著搬，否則測試會覆寫使用者日常的視窗。
    public static func sibling(of sessionURL: URL) -> URL {
        sessionURL.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    public init(url: URL = WindowSessionStore.defaultURL()) {
        self.url = url
    }

    public func save(_ snapshot: WindowSessionSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }

    /// 沒有檔案、壞檔、或由更新的版本寫下的 → nil。
    public func load() -> WindowSessionSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WindowSessionSnapshot.self, from: data),
              snapshot.version <= WindowSessionSnapshot.currentVersion
        else { return nil }
        return snapshot
    }
}
