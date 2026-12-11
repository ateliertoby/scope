import AppKit
import CEFContent

@MainActor
func boot() {
    // stdout 重定向時是 block-buffered，進程被終止會丟失診斷輸出，所以關掉緩衝。
    setvbuf(stdout, nil, _IONBF, 0)

    let app = ScopeApplication.shared
    app.setActivationPolicy(.regular)
    MainMenu.install(into: app)

    // 診斷用：以下入口由環境變數（或 `--dump-layout`）啟動，平時不做任何事。
    if CommandLine.arguments.contains("--dump-layout") {
        LayoutDump.runHeadless()
    }

    // 無頭模式沒有 key window，選單會全部顯示為灰，所以要在真實運行中印。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_DUMP_MENU_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleLiveMenuDump(after: seconds)
    }

    if let seconds = ProcessInfo.processInfo.environment["SCOPE_DUMP_PALETTE_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleLivePaletteDump(after: seconds)
    }

    // 無頭結果可能與實機不同。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_DUMP_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleLiveDump(after: seconds)
    }

    // `SCOPE_VISIT_SITES="url1,url2"`
    if let raw = ProcessInfo.processInfo.environment["SCOPE_VISIT_SITES"] {
        LayoutDump.scheduleSiteOpen(raw)
    }

    if ProcessInfo.processInfo.environment["SCOPE_OPEN_PANEL"] != nil {
        LayoutDump.schedulePanelOpen()
    }

    // `SCOPE_DRILL_PANEL=origins|origin`
    if let depth = ProcessInfo.processInfo.environment["SCOPE_DRILL_PANEL"] {
        LayoutDump.schedulePanelDrill(depth)
    }

    // `SCOPE_EXPORT_REPORT=/path`
    ReportExport.scheduleIfRequested()

    // `SCOPE_SEND_KEYS="t,w,w"`：代按 ⌘ 快捷鍵。
    if let raw = ProcessInfo.processInfo.environment["SCOPE_SEND_KEYS"] {
        let keys = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
        let delay = ProcessInfo.processInfo.environment["SCOPE_SEND_KEYS_AFTER"].flatMap(Double.init) ?? 3
        LayoutDump.scheduleKeySequence(after: delay, keys: keys)
    }

    if let seconds = ProcessInfo.processInfo.environment["SCOPE_OMNIBOX_TEST"].flatMap(Double.init) {
        LayoutDump.scheduleOmniboxTest(after: seconds)
    }

    if let seconds = ProcessInfo.processInfo.environment["SCOPE_FOCUS_SWITCH_TEST"].flatMap(Double.init) {
        LayoutDump.scheduleFocusSwitchTest(after: seconds)
    }

    if let seconds = ProcessInfo.processInfo.environment["SCOPE_CLOSE_TAB_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleTabChurn(after: seconds)
    }

    // `SCOPE_TABS_TEST=N`
    TabsDiagnostics.scheduleIfRequested()

    // `SCOPE_NAV_TEST=N`
    NavigationDiagnostics.scheduleIfRequested()

    // `SCOPE_SOAK_MINUTES`／`SCOPE_MEM_TEST`
    SoakDiagnostics.scheduleIfRequested()

    // `SCOPE_OBS_TEST=1`
    ObservationDiagnostics.scheduleIfRequested()

    // `SCOPE_DOWNLOAD_TEST=N`
    DownloadDiagnostics.scheduleIfRequested()

    // `SCOPE_POPUP_TEST=N`
    PopupDiagnostics.scheduleIfRequested()

    // `SCOPE_FIND_TEST=N`
    FindDiagnostics.scheduleIfRequested()

    // `SCOPE_SESSION_TEST`／`SEED`／`RESTORE`
    SessionDiagnostics.scheduleIfRequested()

    // `SCOPE_OPENURL_TEST`／`OPENURL_WARM_TEST`
    OpenURLDiagnostics.scheduleIfRequested()

    // `SCOPE_DRAG_TEST=N`
    DragDiagnostics.scheduleIfRequested()

    // `SCOPE_SHARE_TEST=N`
    ShareDiagnostics.scheduleIfRequested()

    // `SCOPE_HIB_TEST=guards|budget|all`
    HibernationDiagnostics.scheduleIfRequested()

    // `SCOPE_G5_TEST=1`
    G5Diagnostics.scheduleIfRequested()

    // `SCOPE_PIDMAP_AFTER=N`：印出「分頁 → renderer pid」對應表。
    PidMapDiagnostics.scheduleIfRequested()

    // `SCOPE_DUMP_CEF_AFTER=N`
    CEFDiagnostics.scheduleIfRequested()

    // `SCOPE_INPUT_TEST=N`
    InputDiagnostics.scheduleIfRequested()

    // `SCOPE_HIBERNATE_PROBE=snapshot|hidden|close|oopif|all`
    HibernateProbe.scheduleIfRequested()

    // `SCOPE_SNAPSHOT_TEST=N`
    SnapshotDiagnostics.scheduleIfRequested()

    // `NSApplication.delegate` 不持有 delegate，靠訊息迴圈阻塞住這個 stack frame 保證它活著。
    let delegate = AppDelegate()
    app.delegate = delegate

    // 次序不能變：
    // 1. `CefInitialize` 必須在訊息泵啟動**之前**；放在 `DispatchQueue.main.async` 裡會令 CEF SIGTRAP。
    // 2. 訊息泵要用 `CefRunMessageLoop()`；用 `NSApp.run()` 時 `OnAfterCreated` 永遠不來。
    if CEFEngine.start() {
        StartupTrace.mark(.engineReady)
        StartupTrace.mark(.messageLoop)
        CEFEngine.runMessageLoop()
        print("[scope] 訊息泵返回（app 準備結束）")
    } else {
        NSLog("[Scope] CEF 引擎未啟動：找不到 Chromium Embedded Framework，退回純殼層")
        app.run()
    }

    // `CefShutdown` 一定要在訊息泵結束、browser 關閉之後才呼叫，否則會 crash。
    CEFEngine.shutdown()
    print("[scope] 引擎已關閉，進程結束")
}

boot()
