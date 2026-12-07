import AppKit
import Browser

/// 找出要停靠在旁邊的那個視窗（M6 M2）。幾何計算在 `WindowDockPlanner`。
@MainActor
enum WindowDocking {

    /// 面板、tooltip、狀態列小視窗不可以當錨點。
    private static let minimumAnchorSide: CGFloat = 200

    /// 依次試：`pid`、`bundleID`、目前的前景 app，各取它最前面的視窗；
    /// 都沒有就用最前面的非 Scope 視窗。
    ///
    /// 只讀 bounds／PID／layer，不需要螢幕錄製或輔助使用權限（視窗標題才需要）。
    static func anchorFrame(forPID pid: pid_t?, bundleID: String? = nil) -> (frame: CGRect, screen: NSScreen)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return nil }

        // 清單本身就是 z-order（前 → 後）。自己的視窗永遠不是錨點。
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidates = list.compactMap { info -> (pid: pid_t, bounds: CGRect)? in
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  owner != ownPID,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary),
                  bounds.width >= minimumAnchorSide, bounds.height >= minimumAnchorSide
            else { return nil }
            return (owner, bounds)
        }
        var match: (pid: pid_t, bounds: CGRect)?
        if let pid, pid > 0 { match = candidates.first { $0.pid == pid } }
        if match == nil, let bundleID, !bundleID.isEmpty {
            let pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .map(\.processIdentifier)
            match = candidates.first { pids.contains($0.pid) }
        }
        // 前景是 Scope 自己時配不到：`candidates` 已經排除了 ownPID。
        if match == nil, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            match = candidates.first { $0.pid == front }
        }
        guard let anchor = match ?? candidates.first else { return nil }

        let primaryHeight = NSScreen.screens.first { $0.frame.origin == .zero }?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        let frame = WindowDockPlanner.quartzToAppKit(anchor.bounds, primaryScreenHeight: primaryHeight)
        guard let screen = screen(for: frame) else { return nil }
        return (frame, screen)
    }

    /// 中心點所在的螢幕；中心在所有螢幕之外就取重疊最多的。
    private static func screen(for frame: CGRect) -> NSScreen? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) { return screen }
        func overlap(_ screen: NSScreen) -> CGFloat {
            let rect = screen.frame.intersection(frame)
            return rect.isNull ? 0 : rect.width * rect.height
        }
        return NSScreen.screens.filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) } ?? NSScreen.main
    }
}
