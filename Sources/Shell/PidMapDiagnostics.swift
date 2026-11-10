import CEFContent
import Foundation

/// 印出「分頁標題 → renderer pid」。
///
/// 為什麼需要：對照 Chrome 時，我們要的是**每一個分頁**的 footprint，
/// 但 `proc_pid_rusage` 只給 pid。沒有這張表，就只能靠「記憶體大小排序」
/// 去猜哪個 pid 對應哪個站 —— 而那個猜法在兩個站大小接近時一定錯。
///
/// 這張表本來就有（`Observation.rendererPIDsByBrowser`，觀測層靠它歸因），
/// 只是沒有一條路把它印出來。這一支就是那條路。
///
/// 用法：`SCOPE_PIDMAP_AFTER=720 ./build/Scope.app/Contents/MacOS/Scope`
///（12 分鐘後印一次，正好是頁面靜下來之後）
@MainActor
enum PidMapDiagnostics {

    static func scheduleIfRequested() {
        guard let seconds = ProcessInfo.processInfo.environment["SCOPE_PIDMAP_AFTER"]
            .flatMap(Double.init)
        else { return }

        // `Timer` 的 block 是 `@Sendable`，而 dump 要碰 main-actor 的東西。
        // 包一層 unchecked 盒子（實際一定在 main run loop 執行，下面的
        // `assumeIsolated` 就是這個意思）—— 與 C6 的 DragDiagnostics 同一個做法。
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
            // 「—」代表握手未完成或 renderer 已死，不要印 0 個讓人以為「這個分頁不用記憶體」。
            let text = pids.isEmpty ? "—" : pids.map(String.init).joined(separator: ",")
            print("[pidmap] \(tab.title)\t\(text)")
        }
    }
}
