import CEFContent
import Foundation

/// 印出「分頁標題 → renderer pid」，用來逐個分頁對照 Chrome 的 footprint。
/// 用法：`SCOPE_PIDMAP_AFTER=720 ./build/Scope.app/Contents/MacOS/Scope`（秒）
@MainActor
enum PidMapDiagnostics {

    static func scheduleIfRequested() {
        guard let seconds = ProcessInfo.processInfo.environment["SCOPE_PIDMAP_AFTER"]
            .flatMap(Double.init)
        else { return }

        // `Timer` 的 block 是 `@Sendable`；它一定在 main run loop 執行，所以 unchecked 成立。
        final class Box: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let box = Box { dump() }
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { box.body() }
        }
    }

    private static func dump() {
        guard let controller = WindowManager.shared.primaryController else {
            print("[pidmap] 沒有 primary controller")
            return
        }
        let tabs = controller.debugTabs
        print("[pidmap] 分頁 \(tabs.count) 個")
        for tab in tabs {
            let pids = (Observation.rendererPIDsByBrowser[tab.browserIdentifier] ?? []).sorted()
            // 「—」代表握手未完成或 renderer 已死，不可以印 0。
            let text = pids.isEmpty ? "—" : pids.map(String.init).joined(separator: ",")
            print("[pidmap] \(tab.title)\t\(text)")
        }
    }
}
