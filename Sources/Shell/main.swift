import AppKit
import CEFContent

@MainActor
func boot() {
    // 診斷輸出（print）走的是 stdout，重定向到檔案／管道時是 block-buffered：
    // 進程被 SIGTERM 或 crash 時整段輸出會消失，看起來像「什麼都沒發生」。
    // 這一行令診斷永遠看得到。GUI 正常使用時 stdout 沒有去處，沒有副作用。
    setvbuf(stdout, nil, _IONBF, 0)

    let app = ScopeApplication.shared
    app.setActivationPolicy(.regular)
    MainMenu.install(into: app)

    // 診斷用：不開視窗迴圈，直接把佈局算出來印成數字後結束。
    if CommandLine.arguments.contains("--dump-layout") {
        LayoutDump.runHeadless()
    }

    // 診斷用：真實運行 N 秒後印出選單啟用狀態（無頭模式沒有 key window，會全部顯示為灰）。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_DUMP_MENU_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleLiveMenuDump(after: seconds)
    }

    // 診斷用：真實運行 N 秒後開命令面板，檢查焦點是否在輸入框。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_DUMP_PALETTE_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleLivePaletteDump(after: seconds)
    }

    // 診斷用：正常啟動，N 秒後印出真實運行中的視圖樹（無頭結果可能與實機不同）。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_DUMP_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleLiveDump(after: seconds)
    }

    // 診斷用：SCOPE_VISIT_SITES="url1,url2" —— 開機後開幾個真網站（截圖用）。
    if let raw = ProcessInfo.processInfo.environment["SCOPE_VISIT_SITES"] {
        LayoutDump.scheduleSiteOpen(raw)
    }

    // 診斷用：SCOPE_OPEN_PANEL=1 —— 開機幾秒後打開用量面板（給截圖／人工檢查用）。
    if ProcessInfo.processInfo.environment["SCOPE_OPEN_PANEL"] != nil {
        LayoutDump.schedulePanelOpen()
    }

    // 診斷用：SCOPE_DRILL_PANEL=origins|origin —— 開機後在面板裡點進去（截圖用）。
    if let depth = ProcessInfo.processInfo.environment["SCOPE_DRILL_PANEL"] {
        LayoutDump.schedulePanelDrill(depth)
    }

    // 診斷用：SCOPE_EXPORT_REPORT=/path —— 開機 N 秒後匯出一份報告（C4 的產物）。
    ReportExport.scheduleIfRequested()

    // 診斷用：SCOPE_SEND_KEYS="t,w,w" —— 代按 ⌘ 快捷鍵，驗 responder chain。
    if let raw = ProcessInfo.processInfo.environment["SCOPE_SEND_KEYS"] {
        let keys = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
        let delay = ProcessInfo.processInfo.environment["SCOPE_SEND_KEYS_AFTER"].flatMap(Double.init) ?? 3
        LayoutDump.scheduleKeySequence(after: delay, keys: keys)
    }

    // 診斷用：SCOPE_OMNIBOX_TEST=N —— 網址欄（⌘L）的完整路徑。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_OMNIBOX_TEST"].flatMap(Double.init) {
        LayoutDump.scheduleOmniboxTest(after: seconds)
    }

    // 診斷用：SCOPE_FOCUS_SWITCH_TEST=N —— 分頁切換後焦點有沒有跟著走（C2）。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_FOCUS_SWITCH_TEST"].flatMap(Double.init) {
        LayoutDump.scheduleFocusSwitchTest(after: seconds)
    }

    // 診斷用：SCOPE_CLOSE_TAB_AFTER=N —— 開分頁、關分頁，驗證 teardown 路徑。
    if let seconds = ProcessInfo.processInfo.environment["SCOPE_CLOSE_TAB_AFTER"].flatMap(Double.init) {
        LayoutDump.scheduleTabChurn(after: seconds)
    }

    // 診斷用：SCOPE_TABS_TEST=N —— C3：多分頁、切換不重載、關閉、resize。
    TabsDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_NAV_TEST=N —— C4：導航狀態、選單灰顯、命令面板、⌘1–⌘9。
    NavigationDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_SOAK_MINUTES / SCOPE_MEM_TEST —— C5：長時間 soak 與記憶體。
    SoakDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_OBS_TEST=1 —— M2 C0：renderer 握手（browser_id ↔ pid）。
    ObservationDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_DOWNLOAD_TEST=N —— C3：下載（大小、同名後綴、取消後無殘骸）。
    DownloadDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_POPUP_TEST=N —— C1：新視窗連結、右鍵選單的動作通道。
    PopupDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_FIND_TEST=N —— C2：頁內搜尋（焦點、n/m、逐 tab、ESC）。
    FindDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_SESSION_TEST / SEED / RESTORE —— C4：會話恢復。
    SessionDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_OPENURL_TEST / OPENURL_WARM_TEST —— C5：系統開啟網址。
    OpenURLDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_DRAG_TEST=N —— C6：拖放（檔案／網址／tab 拖出）。
    DragDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_SHARE_TEST=N —— C7：服務（Services）與分享面板。
    ShareDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_HIB_TEST=guards|budget|all —— M3 C3：休眠動作。
    HibernationDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_G5_TEST=1 —— M3 C8：G5 的量測（十個真站、九個休眠、三相位）。
    G5Diagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_PIDMAP_AFTER=N —— 印出「分頁 → renderer pid」對應表。
    // 沒有它，對照 Chrome 時只能靠記憶體大小猜哪個 pid 是哪個站。
    PidMapDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_DUMP_CEF_AFTER=N 之後，用 GetText / PrintToPDF 驗證真的 render 了。
    CEFDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_INPUT_TEST=N —— 焦點、點擊、鍵盤、滾輪的客觀驗證（C2）。
    InputDiagnostics.scheduleIfRequested()

    // 診斷用：SCOPE_HIBERNATE_PROBE=snapshot|hidden|close|oopif|all —— M3 的先驗三問。
    HibernateProbe.scheduleIfRequested()

    // 診斷用：SCOPE_SNAPSHOT_TEST=N —— M3 C2：快照儲存（像素往返、3MB 上限、壞檔）。
    SnapshotDiagnostics.scheduleIfRequested()

    // NSApplication.delegate 是 unowned(unsafe) 語義，不會持有 delegate。
    // 這裡靠 app.run() 阻塞住 stack frame 來保證它活著，直到程式結束。
    let delegate = AppDelegate()
    app.delegate = delegate

    // D8：先出窗，下一輪 run loop 才 init 引擎。
    //
    // 實測 `CefInitialize` 冷啟要 450–600ms。若在
    // `applicationDidFinishLaunching` 同步做，視窗會晚半秒才出現 —— 那半秒
    // 使用者看到的是「按了沒反應」。改成 async 之後，殼先畫出來，
    // 引擎在後面補上；未就緒時開的分頁會排隊（見 CEFSurface）。
    // 順序很重要，兩件事都是實測撞出來的（見 docs/plans/M1.md §5.2）：
    //
    // 1. `CefInitialize` 必須在訊息泵啟動**之前**。放在 `DispatchQueue.main.async`
    //    裡（在 run loop observer 中執行）會令 CEF 在啟動約一秒後 SIGTRAP，
    //    沒有 log、沒有例外訊息。
    // 2. 訊息泵用 `CefRunMessageLoop()`，不是 `NSApp.run()`。用後者時
    //    `CreateBrowser` 回 true 但 `OnAfterCreated` 永遠不來。
    //
    // 代價：啟動時多 ~700ms（冷）/ ~150ms（暖）才見到視窗。D8 原本想用
    // 「先出窗、後 init」避開它，但那條路與第 1 點直接衝突。
    if CEFEngine.start() {
        StartupTrace.mark(.engineReady)
        StartupTrace.mark(.messageLoop)
        CEFEngine.runMessageLoop()
        print("[scope] 訊息泵返回（app 準備結束）")
    } else {
        NSLog("[Scope] CEF 引擎未啟動：找不到 Chromium Embedded Framework，退回純殼層")
        app.run()
    }

    // app.run() 返回 = 使用者已確認結束。此時才關 browser 與引擎；
    // 順序反了（先 CefShutdown 再關 browser）會直接 crash。
    CEFEngine.shutdown()
    print("[scope] 引擎已關閉，進程結束")
}

boot()
