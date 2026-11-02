import AppKit
import CEFKit
import Content

/// CEF 引擎的行程級狀態。
///
/// 這裡放的是「整個 app 只有一份」的東西：初始化、關閉、以及「引擎剛好」的通知。
/// 單一分頁的東西一律放在 `CEFSurface`，不要混進來。
@MainActor
public enum CEFEngine {

    /// `CefInitialize` 成功之後發出。`CEFSurface` 靠它決定何時真的建立 browser。
    ///
    /// 為什麼需要這個通知、而不是在 `CEFSurface.init` 就直接建立：
    /// 冷啟動 `CefInitialize` 要 450–600ms（實測）。D8 的順序是「先出窗、
    /// 下一輪 run loop 才 init 引擎」，所以 surface 會先存在、引擎後到。
    public static let didStartNotification = Notification.Name("app.scope.engineDidStart")

    public static var cachePath: String {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("app.scope.browser").path
    }

    /// framework 是否在 bundle 裡。
    ///
    /// 這個檢查讓同一個 binary 可以在「沒有 CEF」的情況下仍然跑得起來
    /// （`--dump-layout`、單元測試環境）：工廠會退回 `StubSurface`。
    public static var isFrameworkPresent: Bool {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return false }
        let path = frameworks + "/Chromium Embedded Framework.framework"
        return FileManager.default.fileExists(atPath: path)
    }

    /// 啟動引擎。必須在主執行緒，且 `NSApplication` 已建立。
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

    /// renderer 非正常結束的累計次數。
    ///
    /// 主進程活著不代表沒有問題：renderer 崩了 CEF 會顯示「Aw, Snap!」或自動
    /// 重載，app 一切正常。長時間 soak 必須把這個數字算進驗收。
    public static var rendererTerminations: Int {
        Int(ScopeEngine.rendererTerminationCount())
    }

    /// 跑 CEF 的訊息泵（阻塞到 app 結束）。
    ///
    /// **不要**用 `NSApp.run()` 取代它。實測：用 `NSApp.run()` 時
    /// `CreateBrowser` 回傳 true 但 `OnAfterCreated` 永遠不會來 —— CEF 的 UI
    /// thread 工作在它自己的佇列上，而那個佇列只有 CEF 的泵會抽。
    public static func runMessageLoop() {
        ScopeEngine.runMessageLoop()
    }

    /// 診斷用：`SCOPE_NO_BROWSER=1` 時完全不建立 browser。
    ///
    /// 用途是分清「引擎本身有問題」與「建立 browser 有問題」——
    /// 兩者的症狀都是啟動即 crash，但原因差很遠。
    static var browserCreationDisabled: Bool {
        ProcessInfo.processInfo.environment["SCOPE_NO_BROWSER"] == "1"
    }

    /// 是否還有活著的 browser。
    ///
    /// 必須在 `closeAllBrowsers()` **之前**問：`close()` 只是發出請求，
    /// surface 要等到 `OnBeforeClose` 才會離開 registry。
    public static var hasOpenBrowsers: Bool {
        !CEFSurfaceRegistry.live.isEmpty
    }

    /// 所有 browser 都關完之後呼叫一次。已經空了就立即呼叫。
    ///
    /// `terminate` 靠它決定「什麼時候才可以真的結束進程」—— 提前退出會令
    /// 訊息泵停掉，`OnBeforeClose` 永遠不會被派發。
    public static func whenAllBrowsersClosed(_ callback: @escaping () -> Void) {
        CEFTeardown.whenEmpty(callback)
    }

    /// 關閉所有還活著的 browser。非同步，真正結束要等 `OnBeforeClose`。
    public static func closeAllBrowsers() {
        for surface in CEFSurfaceRegistry.live {
            surface.close()
        }
    }

    /// 轉動 run loop 直到所有關閉中的 browser 真的關完（有上限）。
    ///
    /// 為什麼要轉：`CloseBrowser` 之後 CEF 在 UI thread 回呼 `DoClose` /
    /// `OnBeforeClose`，而 UI thread 就是主執行緒。若在 `terminate` 裡面直接
    /// 呼叫 `super.terminate`，AppKit 會馬上停掉 run loop，那些回呼永遠不會
    /// 被抽到 —— 結果就是帶著活著的 browser 去 `CefShutdown`。
    ///
    /// **不要在 `terminate` 裡面呼叫這個**：`terminate` 本身是由 run loop
    /// 回呼進來的，在這裡再轉一圈會令同一個回呼重入（實測 `terminate` 被
    /// 呼叫兩次、退出碼變 1）。它只給 `shutdown()` 用。
    public static func waitForBrowsersToClose(timeout: TimeInterval = 1.5) {
        let deadline = Date().addingTimeInterval(timeout)
        while CEFTeardown.pendingCount > 0, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }

    /// 收尾：關閉所有 browser、等它們真的關掉、然後 `CefShutdown`。
    ///
    /// 為什麼要自己轉 run loop：`CloseBrowser` 之後 CEF 會在 UI thread 回呼
    /// `OnBeforeClose`，而 UI thread 就是主執行緒 —— 也就是我們現在站的這條。
    /// 不轉 run loop，回呼永遠不會來，`CefShutdown` 就會在 browser 還活著時
    /// 被呼叫（CEF 會 crash 或留下殘骸）。
    public static func shutdown() {
        guard isRunning else { return }

        NSLog("[scope] shutdown 開始，關閉所有 browser")
        closeAllBrowsers()
        waitForBrowsersToClose(timeout: 2.0)

        ScopeEngine.shutdown()
    }
}

/// 關閉中的 surface，暫時被這裡強引用住。
///
/// CEF 的關閉是非同步的：呼叫 `CloseBrowser` 之後 view 與 client 都還需要活著，
/// 直到 `OnBeforeClose`。但 tab 一關，Swift 那邊對 surface 的引用就斷了。
/// 所以關閉期間把它放進來，收到 `OnBeforeClose` 才放手。
@MainActor
enum CEFTeardown {

    private static var closing: [CEFSurface] = []

    /// 全部關完之後要執行的回呼（`terminate` 用）。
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

/// 還活著的 surface。（弱引用：不會因為診斷而延長任何東西的壽命。）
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
