import AppKit
import CEFKit
import Content

/// CEF 引擎的行程級狀態（初始化、關閉）。單一分頁的狀態放在 `CEFSurface`。
@MainActor
public enum CEFEngine {

    /// `CefInitialize` 成功之後發出。視窗先於引擎出現，`CEFSurface` 靠它決定何時建立 browser。
    public static let didStartNotification = Notification.Name("app.scope.engineDidStart")

    public static var cachePath: String {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("app.scope.browser").path
    }

    /// framework 是否在 bundle 裡。沒有時（`--dump-layout`、單元測試）工廠會退回 `StubSurface`。
    public static var isFrameworkPresent: Bool {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return false }
        let path = frameworks + "/Chromium Embedded Framework.framework"
        return FileManager.default.fileExists(atPath: path)
    }

    /// 必須在主執行緒，且 `NSApplication` 已建立。
    @discardableResult
    public static func start() -> Bool {
        if ScopeEngine.isRunning() {
            return true
        }
        guard isFrameworkPresent else {
            return false
        }
        let started = ScopeEngine.start(withCachePath: cachePath, locale: nil)
        if started {
            NotificationCenter.default.post(name: didStartNotification, object: nil)
        }
        return started
    }

    public static var isRunning: Bool {
        ScopeEngine.isRunning()
    }

    /// renderer 非正常結束的累計次數。renderer 崩潰時主進程仍然正常，只能靠這個數字發現。
    public static var rendererTerminations: Int {
        Int(ScopeEngine.rendererTerminationCount())
    }

    /// 跑 CEF 的訊息泵，阻塞到 app 結束。
    /// 不可以用 `NSApp.run()` 取代：`CreateBrowser` 會回 true，但 `OnAfterCreated` 永遠不會來。
    public static func runMessageLoop() {
        ScopeEngine.runMessageLoop()
    }

    /// 診斷用：`SCOPE_NO_BROWSER=1` 時不建立 browser，用來分辨引擎問題與 browser 建立問題。
    static var browserCreationDisabled: Bool {
        ProcessInfo.processInfo.environment["SCOPE_NO_BROWSER"] == "1"
    }

    /// 必須在 `closeAllBrowsers()` 之前問：surface 在 `OnBeforeClose` 之後才會離開 registry。
    public static var hasOpenBrowsers: Bool {
        !CEFSurfaceRegistry.live.isEmpty
    }

    /// 所有 browser 關完之後呼叫一次；已經空了就立即呼叫。
    /// `terminate` 要等它：提前退出會停掉訊息泵，`OnBeforeClose` 永遠不會被派發。
    public static func whenAllBrowsersClosed(_ callback: @escaping () -> Void) {
        CEFTeardown.whenEmpty(callback)
    }

    /// 非同步，真正結束要等 `OnBeforeClose`。
    public static func closeAllBrowsers() {
        for surface in CEFSurfaceRegistry.live {
            surface.close()
        }
    }

    /// 轉動 run loop 直到關閉中的 browser 真的關完（有上限），否則 `OnBeforeClose` 不會被抽到。
    /// 只給 `shutdown()` 用：在 `terminate` 裡呼叫會重入同一個 run loop 回呼。
    public static func waitForBrowsersToClose(timeout: TimeInterval = 1.5) {
        let deadline = Date().addingTimeInterval(timeout)
        while CEFTeardown.pendingCount > 0, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }

    /// 關閉所有 browser、等 `OnBeforeClose`，然後 `CefShutdown`。
    /// browser 還活著時呼叫 `CefShutdown` 會 crash。
    public static func shutdown() {
        guard isRunning else { return }

        NSLog("[scope] shutdown 開始，關閉所有 browser")
        closeAllBrowsers()
        waitForBrowsersToClose(timeout: 2.0)

        ScopeEngine.shutdown()
    }
}

/// 強引用住關閉中的 surface：`CloseBrowser` 是非同步的，view 與 client 必須活到 `OnBeforeClose`。
@MainActor
enum CEFTeardown {

    private static var closing: [CEFSurface] = []

    private static var emptyCallbacks: [() -> Void] = []

    static func retain(_ surface: CEFSurface) {
        guard !closing.contains(where: { $0 === surface }) else { return }
        closing.append(surface)
    }

    static func release(_ surface: CEFSurface) {
        closing.removeAll { $0 === surface }
        guard closing.isEmpty, !emptyCallbacks.isEmpty else { return }
        let callbacks = emptyCallbacks
        emptyCallbacks.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    static func whenEmpty(_ callback: @escaping () -> Void) {
        if closing.isEmpty {
            callback()
        } else {
            emptyCallbacks.append(callback)
        }
    }

    static var pendingCount: Int { closing.count }
}

/// 還活著的 surface（弱引用，不延長壽命）。
@MainActor
public enum CEFSurfaceRegistry {

    private final class WeakBox {
        weak var surface: CEFSurface?
        init(_ surface: CEFSurface) { self.surface = surface }
    }

    private static var boxes: [WeakBox] = []

    static func add(_ surface: CEFSurface) {
        boxes.removeAll { $0.surface == nil }
        boxes.append(WeakBox(surface))
    }

    public static var live: [CEFSurface] {
        boxes.compactMap(\.surface)
    }
}
