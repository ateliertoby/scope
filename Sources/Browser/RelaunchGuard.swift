import Foundation

/// 「現在重啟會不會打斷人」的輸入。全部是值，由殼層填好再交給 `RelaunchGuard`。
public struct RelaunchStatus: Sendable, Equatable {
    public let isAppActive: Bool
    /// 距離使用者上一次在 Scope 裡點擊／打字／捲動幾秒。從未碰過是 `.infinity`。
    public let secondsSinceLastUserInteraction: Double
    public let hasOpenJSDialog: Bool
    public let hasActiveDownload: Bool

    public init(isAppActive: Bool, secondsSinceLastUserInteraction: Double,
                hasOpenJSDialog: Bool, hasActiveDownload: Bool) {
        self.isAppActive = isAppActive
        self.secondsSinceLastUserInteraction = secondsSinceLastUserInteraction
        self.hasOpenJSDialog = hasOpenJSDialog
        self.hasActiveDownload = hasActiveDownload
    }
}

public enum RelaunchDecision: Sendable, Equatable {
    case allow
    case busy(reason: String)
}

/// Agent 要求 Scope 自我重啟時的閘。純判斷，不碰 AppKit。
public enum RelaunchGuard {

    public static let defaultIdleThreshold: Double = 20.0

    /// `force` 是使用者明確要求的，所以連對話盒與下載都不擋。
    public static func evaluate(_ status: RelaunchStatus,
                                idleThreshold: Double = defaultIdleThreshold,
                                force: Bool = false) -> RelaunchDecision {
        if force { return .allow }
        if status.hasOpenJSDialog { return .busy(reason: "JS dialog is open") }
        if status.hasActiveDownload { return .busy(reason: "download in progress") }
        if status.isAppActive { return .busy(reason: "Scope is currently active") }
        // 寫成「不是 >=」而不是「<」：NaN 要落在 busy 那一邊。
        let idle = status.secondsSinceLastUserInteraction
        guard idle >= max(0, idleThreshold) else {
            return .busy(reason: "user interacted recently (\(wholeSeconds(idle))s ago; "
                + "idle threshold \(wholeSeconds(idleThreshold))s)")
        }
        return .allow
    }

    /// 不用 `Int(_:)`：它遇到 inf／NaN 會直接 trap。
    private static func wholeSeconds(_ value: Double) -> String {
        String(format: "%.0f", value.rounded())
    }
}
