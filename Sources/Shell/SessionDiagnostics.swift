import AppKit
import Browser
import CEFContent
import Content
import Foundation

/// 會話恢復診斷，由 `scripts/regress.sh` 串起來：
/// - `SCOPE_SESSION_SEED=5`：開分頁、寫入、印 `SEED-READY`，等外面 `kill -9`。
/// - `SCOPE_SESSION_RESTORE=1`：讀回並斷言；期望數量由 `SCOPE_SESSION_EXPECT` 傳入。
/// - `SCOPE_SESSION_TEST=3`：同一個進程內寫入，再由另一條連線讀回。
@MainActor
enum SessionDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0
    private static var mode = ""
    private static var seedCount = 0
    private static var expectedCount = 0

    // MARK: - 入口

    static func scheduleIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard env["SCOPE_SESSION_SEED"] != nil
                || env["SCOPE_SESSION_RESTORE"] != nil
                || env["SCOPE_SESSION_TEST"] != nil
                || env["SCOPE_SESSION_MIGRATE"] != nil
                || env["SCOPE_SESSION_TOOFUTURE"] != nil else { return }

        // SEED 模式會被 SIGKILL，沒有機會 flush，所以 stdout 要無緩衝。
        setvbuf(stdout, nil, _IONBF, 0)

        if let count = env["SCOPE_SESSION_SEED"].flatMap(Int.init), count > 0 {
            mode = "seed"
            seedCount = count
            waitForWindow(after: 1.5) { seed() }
            return
        }
        if let delay = env["SCOPE_SESSION_RESTORE"].flatMap(Double.init) {
            mode = "restore"
            expectedCount = env["SCOPE_SESSION_EXPECT"].flatMap(Int.init) ?? 0
            waitForWindow(after: delay) { verifyRestore() }
            return
        }
        if let delay = env["SCOPE_SESSION_TEST"].flatMap(Double.init) {
            mode = "test"
            waitForWindow(after: delay) { roundTrip() }
            return
        }
        if let delay = env["SCOPE_SESSION_MIGRATE"].flatMap(Double.init) {
            mode = "migrate"
            expectedCount = env["SCOPE_SESSION_EXPECT"].flatMap(Int.init) ?? 0
            waitForWindow(after: delay) { verifyMigration() }
            return
        }
        if let delay = env["SCOPE_SESSION_TOOFUTURE"].flatMap(Double.init) {
            mode = "toofuture"
            waitForWindow(after: delay) { verifyRefusal() }
        }
    }

    // MARK: - 輸出

    private static func check(_ ok: Bool, _ message: String) {
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    private static func note(_ message: String) {
        print("  [state] \(message)")
    }

    private static func finish() {
        print("")
        print("結果：\(failures == 0 ? "PASS" : "FAIL（\(failures) 條）")")
        if ProcessInfo.processInfo.environment["SCOPE_SESSION_QUIT"] != nil {
            NSApp.terminate(nil)
        }
    }

    private static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        // 不用 `Timer`：它的 block 是 `@Sendable`，不可以捕捉 `@MainActor` 的值。
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated { body() }
        }
    }

    // 用 static 槽位：遞歸的區域函式不是 Sendable。同時只有一個輪詢在跑。
    private static var pollCondition: (@MainActor () -> Bool)?
    private static var pollBody: (@MainActor () -> Void)?
    private static var pollDeadline = Date()

    /// 等到條件成立；超時也照跑，讓後面的斷言自己紅。
    private static func poll(until condition: @escaping @MainActor () -> Bool,
                             timeout: Double = 20,
                             then body: @escaping @MainActor () -> Void) {
        pollCondition = condition
        pollBody = body
        pollDeadline = Date().addingTimeInterval(timeout)
        pollTick()
    }

    private static func pollTick() {
        guard let condition = pollCondition, let body = pollBody else { return }
        if condition() || Date() > pollDeadline {
            pollCondition = nil
            pollBody = nil
            body()
            return
        }
        after(0.2) { pollTick() }
    }

    private static func waitForWindow(after delay: Double,
                                      then body: @escaping @MainActor () -> Void) {
        after(delay) {
            // 條件裡要再叫 `findController()`：static 的 `controller` 這時還未賦值。
            poll(until: { findController()?.window?.isVisible == true }) {
                guard let controller = findController() else {
                    check(false, "找得到主視窗")
                    return finish()
                }
                self.controller = controller
                body()
            }
        }
    }

    private static func findController() -> BrowserWindowController? {
        NSApp.windows
            .compactMap { $0.windowController as? BrowserWindowController }
            .first
    }

    private static func currentURLs(_ controller: BrowserWindowController) -> [String] {
        controller.debugTabs.map(\.url)
    }

    // MARK: - SEED

    /// 開 N 個分頁、active 設在中間、寫入會話，然後繼續活著等外面殺。
    private static func seed() {
        guard let controller else { return finish() }

        // 真實檔案 + 不同 query：網址各不相同，而且測得到標題有沒有存對。
        let base = Bundle.main.url(forResource: "selftest", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-session-seed.html")
        // 長頁一定要是指數 2（下面 active 那一個）：只有 active 分頁在重啟時真的載入。
        let tallIndex = ProcessInfo.processInfo.environment["SCOPE_SESSION_TALL"] != nil ? 2 : -1
        let tallURL = tallPageURL()
        let urls = (0..<seedCount).map { index -> URL in
            index == tallIndex ? tallURL : URL(string: base.absoluteString + "?seed=\(index)")!
        }
        controller.debugCloseAllTabs()
        controller.debugOpenTabs(urls: urls)

        poll(until: { controller.debugTabs.count == seedCount }) {
            // 等標題載入完成再寫。
            after(1.5) {
                let middle = min(2, controller.debugTabs.count - 1)
                controller.debugActivate(index: middle)

                guard let target = ProcessInfo.processInfo.environment["SCOPE_SESSION_SEED_SCROLL"]
                        .flatMap(Double.init) else {
                    finishSeed(controller: controller, middle: middle, expectedScroll: nil)
                    return
                }
                // 位置由頁面節流回報（300ms），不等就會寫到 0。
                controller.debugApplyScroll(toY: target, at: middle) { value in
                    // `applyScroll` 回的是讀回值，寫入用的是 registry，所以要再等一次回報。
                    after(0.8) {
                        controller.debugReadScrollY(at: middle) { readBack in
                            print("SEED-SCROLL " + (readBack.map { String(format: "%.2f", $0) } ?? "nil"))
                            check(ScrollCapture.isRestored(target: target, actual: readBack),
                                  "種子：捲到 \(Int(target))（讀回 \(readBack.map { String(format: "%.0f", $0) } ?? "nil")）")
                            check(ScrollCapture.isRestored(target: target, actual: value),
                                  "種子：`applyScroll` 自己也讀到 \(Int(target))"
                                  + "（\(value.map { String(format: "%.0f", $0) } ?? "nil")）")
                            finishSeed(controller: controller, middle: middle,
                                       expectedScroll: target)
                        }
                    }
                }
            }
        }
    }

    /// 夠長、捲得動的本地頁。檔名固定：SEED 與 RESTORE 是兩個進程，要指著同一個檔案。
    private static func tallPageURL() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scope-session-tall.html")
        if !FileManager.default.fileExists(atPath: url.path) {
            var sections = ""
            for _ in 0..<8 {
                sections += "<div class=\"box\"></div>"
            }
            let html = """
            <!DOCTYPE html><meta charset="utf-8"><title>Session Tall</title>
            <style>html,body{margin:0;background:rgb(240,240,250);font:16px -apple-system}
            .box{height:1000px;border-bottom:1px solid rgba(0,0,0,.15)}</style>
            <body>\(sections)</body>
            """
            try? html.write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    private static func finishSeed(controller: BrowserWindowController, middle: Int,
                                   expectedScroll: Double?) {
        // 寫入之前先驗快照裡的位置：頁面捲到了，不代表我們記住了。
        if let expectedScroll {
            let snapshot = controller.debugSessionSnapshot()
            let value = snapshot.tabs.indices.contains(middle)
                ? snapshot.tabs[middle].scrollY : nil
            check(ScrollCapture.isRestored(target: expectedScroll,
                                           actual: snapshot.tabs.indices.contains(middle)
                                               ? snapshot.tabs[middle].scrollY : nil),
                  "種子：快照裡的位置是 \(Int(expectedScroll))"
                  + "（現在 \(value.map { String(format: "%.2f", $0) } ?? "nil")）")
        }
        controller.debugFlushSession(cleanExit: false)
        print("SEED-READY count=\(controller.debugTabs.count) active=\(middle)")
        print("SEED-URLS " + currentURLs(controller).joined(separator: "|"))
        note("資料庫：\(controller.debugSessionPath)")
        note("schema=\(controller.debugSessionSchemaVersion.map(String.init) ?? "nil")"
             + " 寫入次數=\(controller.debugSessionSaveCount)"
             + " 錯誤=\(controller.debugSessionLastError ?? "無")")
        if let error = controller.debugSessionLastError {
            check(false, "種子寫入沒有錯誤（\(error)）")
        }
        print("SEED-DONE")
    }

    // MARK: - RESTORE

    private static func verifyRestore() {
        guard let controller else { return finish() }
        let tabs = controller.debugTabs

        print("RESTORE-READY count=\(tabs.count)")
        print("RESTORE-URLS " + tabs.map(\.url).joined(separator: "|"))
        note("資料庫：\(controller.debugSessionPath)")
        note("休眠=\(controller.debugHibernatedCount) 真引擎=\(controller.debugRealSurfaceCount)"
             + " schema=\(controller.debugSessionSchemaVersion.map(String.init) ?? "nil")")

        if expectedCount > 0 {
            check(tabs.count == expectedCount, "分頁數 \(expectedCount)（現在 \(tabs.count)）")
        }
        check(!tabs.isEmpty, "至少有一個分頁（不是恢復成空白視窗）")

        let activeIndex = controller.debugActiveIndex
        if let expectedActive = ProcessInfo.processInfo.environment["SCOPE_SESSION_EXPECT_ACTIVE"]
            .flatMap(Int.init) {
            check(activeIndex == expectedActive, "active 是第 \(expectedActive) 個（現在 \(activeIndex.map(String.init) ?? "nil")）")
        }

        // 只有 active 有真引擎。
        check(controller.debugRealSurfaceCount == 1,
              "只有 1 個分頁有真引擎（現在 \(controller.debugRealSurfaceCount)）")
        // 用期望值而不是 `tabs.count - 1`：只恢復到 1 個分頁時後者是 0 == 0。
        let expectedHibernated = max((expectedCount > 0 ? expectedCount : tabs.count) - 1, 0)
        check(controller.debugHibernatedCount == expectedHibernated,
              "其餘 \(expectedHibernated) 個休眠（現在 \(controller.debugHibernatedCount)）")

        // 位置驗完才可以切分頁：位置綁在 active 上，並行會令斷言沒有跑到。
        let rest = { verifyRenderersAndHydrate(controller: controller, tabs: tabs,
                                              activeIndex: activeIndex) }
        if let expected = ProcessInfo.processInfo.environment["SCOPE_SESSION_EXPECT_SCROLL"]
            .flatMap(Double.init) {
            pollRestoredScroll(until: expected) {
                check(ScrollCapture.isRestored(target: expected, actual: restoreScrollValue),
                      "恢復之後捲回 \(Int(expected))（讀回 "
                      + "\(restoreScrollValue.map { String(format: "%.2f", $0) } ?? "nil")）")
                verifyStoredScroll(expected: expected, controller: controller)
                rest()
            }
        } else {
            rest()
        }
    }

    /// renderer 數、active 分頁真的載入、切一個休眠分頁。必須在位置驗證完成之後才呼叫。
    private static func verifyRenderersAndHydrate(controller: BrowserWindowController,
                                                  tabs: [BrowserWindowController.DebugTabInfo],
                                                  activeIndex: Int?) {
        // CEF 會留一個 spare renderer，所以只斷言「少於分頁數」。
        after(1.5) {
            let renderersBefore = ProcessSampler.renderers().count
            note("重開後 renderer 數：\(renderersBefore)（分頁 \(tabs.count) 個）")
            check(renderersBefore >= 1, "active 分頁的 renderer 起來了（\(renderersBefore)）")
            check(renderersBefore < tabs.count,
                  "renderer 少於分頁數（\(renderersBefore) < \(tabs.count)）——休眠分頁沒有偷開進程")

            guard let active = controller.debugActiveCEFSurface else {
                check(false, "active 分頁是 CEFSurface")
                return finish()
            }
            check(active.isBrowserCreated, "active 分頁的引擎已建立")
            check(active.currentURL != nil, "active 分頁真的載入了（currentURL 非 nil）")

            let hibernatedIndex = (0..<tabs.count).first { index in
                index != activeIndex && controller.debugSurface(at: index) == nil
            }
            guard let target = hibernatedIndex else {
                check(false, "找得到一個休眠分頁")
                return finish()
            }
            controller.debugActivate(index: target)

            poll(until: { controller.debugSurface(at: target) != nil }, timeout: 12) {
                check(controller.debugSurface(at: target) != nil,
                      "切到休眠分頁之後它才有引擎（第 \(target) 個）")
                check(controller.debugRealSurfaceCount == 2,
                      "真引擎變成 2 個（現在 \(controller.debugRealSurfaceCount)）")
                check(controller.debugHibernatedCount == tabs.count - 2,
                      "休眠剩下 \(tabs.count - 2) 個（現在 \(controller.debugHibernatedCount)）")
                check(controller.debugActiveIndex == target,
                      "切過去之後 active 是第 \(target) 個")

                after(1.5) {
                    let renderersAfter = ProcessSampler.renderers().count
                    note("hydrate 之後 renderer 數：\(renderersAfter)")
                    check(renderersAfter >= renderersBefore,
                          "hydrate 之後 renderer 沒有變少（\(renderersBefore) → \(renderersAfter)）")
                    check(renderersAfter < tabs.count,
                          "仍然少於分頁數（\(renderersAfter) < \(tabs.count)）")

                    // 寫回去，下一次啟動仍然看到同一份。
                    controller.debugFlushSession(cleanExit: false)
                    finish()
                }
            }
        }
    }

    // MARK: - MIGRATE（v1 → v2）

    /// 驗外面造的 v1 資料庫遷移之後的樣子。只讀另一條連線，不看 UI。
    private static func verifyMigration() {
        guard let controller else { return finish() }
        let path = controller.debugSessionPath
        print("MIGRATE-READY path=\(path)")
        note("schema=\(controller.debugSessionSchemaVersion.map(String.init) ?? "nil")"
             + " 錯誤=\(controller.debugSessionLastError ?? "無")")

        check(controller.debugSessionSchemaVersion == SessionStore.schemaVersion,
              "遷移之後 schema 是 \(SessionStore.schemaVersion)（現在 "
              + "\(controller.debugSessionSchemaVersion.map(String.init) ?? "nil")）")
        check(controller.debugSessionLastError == nil,
              "開啟沒有錯誤（\(controller.debugSessionLastError ?? "無")）")

        let backup = path + ".v1.bak"
        check(FileManager.default.fileExists(atPath: backup), "遷移之前留下了 v1 備份")
        // 只讀版本，不可以開啟備份：開啟會把它也遷移。
        check(SessionStore.onDiskVersion(path: backup) == 1,
              "備份本身仍然是 v1（現在 \(SessionStore.onDiskVersion(path: backup).map(String.init) ?? "nil")）")

        do {
            let reader = try SessionStore(path: path)
            defer { reader.close() }
            guard let loaded = reader.load() else {
                check(false, "另一條連線讀得回會話")
                return finish()
            }
            print("MIGRATE-URLS " + loaded.tabs.map(\.url.absoluteString).joined(separator: "|"))
            check(loaded.tabs.count == expectedCount,
                  "分頁數 \(expectedCount)（現在 \(loaded.tabs.count)）")
            check(loaded.tabs.allSatisfy { $0.scrollY == 0 },
                  "v1 的每一行都得到 scroll_y = 0（現在 \(loaded.tabs.map(\.scrollY))）")
            check(loaded.tabs.filter(\.isActive).count == 1, "只有一個 active")
        } catch {
            check(false, "另一條連線可以開啟資料庫（\(error)）")
        }
        finish()
    }

    // MARK: - TOO FUTURE（版本 > 2）

    /// 版本比這個 build 新 → 當作沒有會話，而且資料庫（包括版本號）不可以被改動。
    private static func verifyRefusal() {
        guard let controller else { return finish() }
        let path = controller.debugSessionPath
        print("REFUSAL-READY path=\(path)")
        let error = controller.debugSessionLastError ?? ""
        note("錯誤=\(error.isEmpty ? "無" : error)")
        check(error.contains("拒絕開啟"), "版本太新 → 拒絕開啟（\(error.isEmpty ? "沒有錯誤" : error)）")
        check(controller.debugTabs.count == 1,
              "當作沒有會話：只有一個新分頁（現在 \(controller.debugTabs.count)）")
        check(SessionStore.onDiskVersion(path: path) == 99,
              "拒絕時沒有改動那個資料庫（版本仍然 "
              + "\(SessionStore.onDiskVersion(path: path).map(String.init) ?? "nil")）")
        finish()
    }

    // MARK: - 位置的讀回

    private static var restoreScrollValue: Double?

    /// 輪詢 `window.scrollY`：位置在載入完成之後才套用，不能只讀一次。
    private static var scrollPollExpected: Double = 0
    private static var scrollPollIndex = 0
    private static var scrollPollDeadline = Date()
    private static var scrollPollBody: (@MainActor () -> Void)?

    /// 用 static 槽位：區域函式不是 Sendable（見 `poll(until:)`）。
    private static func pollRestoredScroll(until expected: Double,
                                           timeout: Double = 20,
                                           then body: @escaping @MainActor () -> Void) {
        guard let controller else { return body() }
        scrollPollExpected = expected
        scrollPollIndex = controller.debugActiveIndex ?? 0
        scrollPollDeadline = Date().addingTimeInterval(timeout)
        scrollPollBody = body
        scrollPollStep()
    }

    private static func scrollPollStep() {
        guard let controller, let body = scrollPollBody else { return }
        controller.debugReadScrollY(at: scrollPollIndex) { value in
            restoreScrollValue = value
            if let value, ScrollCapture.isRestored(target: scrollPollExpected, actual: value) {
                scrollPollBody = nil
                return body()
            }
            if Date() > scrollPollDeadline {
                scrollPollBody = nil
                return body()
            }
            after(0.25) { scrollPollStep() }
        }
    }

    /// 直接驗資料庫裡的 `scroll_y`，證明位置真的跨進程，而不只是畫面捲到了。
    private static func verifyStoredScroll(expected: Double, controller: BrowserWindowController) {
        // 先 flush 再讀：自動寫入有 5 秒節流，直接讀會視乎時序。
        controller.debugFlushSession(cleanExit: false)
        do {
            let reader = try SessionStore(path: controller.debugSessionPath)
            defer { reader.close() }
            guard let loaded = reader.load(),
                  let active = loaded.tabs.first(where: { $0.isActive }) else {
                check(false, "資料庫裡有 active 分頁")
                return
            }
            check(ScrollCapture.isRestored(target: expected, actual: active.scrollY),
                  "資料庫裡也記住了同一個位置（\(String(format: "%.2f", active.scrollY))）")
        } catch {
            check(false, "另一條連線可以開啟資料庫（\(error)）")
        }
    }

    // MARK: - ROUND TRIP

    /// 寫入之後由另一條連線讀回，證明資料真的落到磁碟。
    private static func roundTrip() {
        guard let controller else { return finish() }
        let path = controller.debugSessionPath
        print("會話往返測試：\(path)")
        if let override = ProcessInfo.processInfo.environment["SCOPE_SESSION_PATH"] {
            // 用暫存檔時不驗預設路徑，但要說出來。
            note("使用 SCOPE_SESSION_PATH 覆寫：\(override)")
        } else {
            check(path.hasSuffix("Scope/Default/session.db"),
                  "資料庫在 ~/Library/Application Support/Scope/Default/session.db")
        }
        check(controller.debugSessionSchemaVersion == SessionStore.schemaVersion,
              "schema 版本是 \(SessionStore.schemaVersion)（現在 \(controller.debugSessionSchemaVersion.map(String.init) ?? "nil")）")

        // 先關掉全部分頁：啟動時有幾個分頁取決於使用者的會話。
        controller.debugCloseAllTabs()
        let base = Bundle.main.url(forResource: "selftest", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-session-test.html")
        let tall = tallPageURL()
        let urls = (0..<5).map { index -> URL in
            index == 2 ? tall : URL(string: base.absoluteString + "?roundtrip=\(index)")!
        }
        controller.debugOpenTabs(urls: urls)

        poll(until: { controller.debugTabs.count == 5 }) {
            after(1.2) {
                controller.debugActivate(index: 2)
                let savesBefore = controller.debugSessionSaveCount
                let scrollTarget = ProcessInfo.processInfo.environment["SCOPE_SESSION_RT_SCROLL"]
                    .flatMap(Double.init) ?? 3000

                // 不可以呼叫 flush：只有這裡驗到節流自動寫入，以及它會帶捲動位置。
                controller.debugApplyScroll(toY: scrollTarget, at: 2) { applied in
                after(0.8) {
                // 等「包含位置的那一次」寫入，不是第一次：負載高時第一次可能先寫入 0。
                poll(until: {
                    guard controller.debugSessionSaveCount > savesBefore,
                          let disk = try? SessionStore(path: path).load(),
                          disk.tabs.indices.contains(2) else { return false }
                    return ScrollCapture.isRestored(target: scrollTarget,
                                                    actual: disk.tabs[2].scrollY)
                }, timeout: 25) {
                check(controller.debugSessionSaveCount > savesBefore,
                      "不用指令：節流自己寫了一次（\(savesBefore) → \(controller.debugSessionSaveCount)）")
                if let onDisk = try? SessionStore(path: path).load() {
                    check(onDisk.tabs.count == 5, "磁碟上已經是 5 個分頁（靠自動寫入）")
                    check(onDisk.tabs.map(\.isActive) == controller.debugTabs.map(\.isActive),
                          "自動寫入的 active 也對")
                    check(ScrollCapture.isRestored(target: scrollTarget,
                                                  actual: onDisk.tabs.indices.contains(2)
                                                      ? onDisk.tabs[2].scrollY : nil),
                          "自動寫入也帶住位置（磁碟上是 "
                          + "\(onDisk.tabs.indices.contains(2) ? String(format: "%.2f", onDisk.tabs[2].scrollY) : "nil")"
                          + "，目標 \(Int(scrollTarget))）")
                    print("RT-SCROLL applied="
                          + "\(applied.map { String(format: "%.2f", $0) } ?? "nil")"
                          + " onDisk=\(String(format: "%.2f", onDisk.tabs.indices.contains(2) ? onDisk.tabs[2].scrollY : -1))")
                } else {
                    check(false, "自動寫入之後讀得回資料庫")
                }

                controller.debugFlushSession(cleanExit: false)

                let live = controller.debugTabs
                check(live.count == 5, "現在有 5 個分頁（\(live.count)）")
                check(controller.debugSessionLastError == nil,
                      "寫入沒有錯誤（\(controller.debugSessionLastError ?? "無")）")

                do {
                    // 另一個連線，不共用記憶體狀態。
                    let reader = try SessionStore(path: path)
                    guard let loaded = reader.load() else {
                        check(false, "另一個連線讀得回會話")
                        return finish()
                    }
                    check(loaded.tabs.map(\.url.absoluteString) == live.map(\.url),
                          "讀回的網址次序與現在完全一樣（\(loaded.tabs.count) 個）")
                    check(loaded.tabs.map(\.isActive) == live.map(\.isActive),
                          "active 標記讀回來一樣")
                    check(loaded.tabs.filter(\.isActive).count == 1,
                          "只有一個 active")
                    check(loaded.tabs.map(\.title) == live.map(\.title),
                          "標題也存下來了")
                    check(!loaded.cleanExit, "未正常退出 → clean_exit = 0")

                    let plan = SessionRestore.plan(for: loaded)
                    check(plan.count == 5, "計劃有 5 個分頁（\(plan.count)）")
                    check(plan.filter { !$0.isHibernated }.count == 1,
                          "計劃中只有 1 個要真的載入")
                    check(plan.filter(\.isHibernated).count == 4,
                          "計劃中 4 個休眠")
                    check(plan[2].isActive && !plan[2].isHibernated,
                          "第 3 個是 active 而且不休眠")
                } catch {
                    check(false, "另一個連線可以開啟資料庫（\(error)）")
                }

                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
                check(size > 0, "資料庫檔案不是空的（\(size) bytes）")
                finish()
                }
                }
                }
            }
        }
    }
}
