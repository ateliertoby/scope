import AppKit
import Browser
import CEFContent
import Content
import Foundation

/// C4 的驗收台：會話恢復。
///
/// 這一節最關鍵的一條**不可能在單一進程裡驗**：`kill -9` 之後重開，
/// 分頁要全部回來。所以拆成三個模式，由 `scripts/regress.sh` 串起來：
///
/// | 模式 | 做甚麼 | 誰來殺 |
/// |---|---|---|
/// | `SCOPE_SESSION_SEED=5` | 開 5 個分頁、記下真正的網址、寫入、印 `SEED-READY` | 外面的 `kill -9` |
/// | `SCOPE_SESSION_RESTORE=1` | 啟動時讀回會話，斷言數量／次序／休眠數／renderer 數 | 自己（`SCOPE_SESSION_QUIT`） |
/// | `SCOPE_SESSION_TEST=3` | 同一個進程內「寫入 → 另一條連線讀回 → 對比」 | 自己 |
///
/// `RESTORE` 那一邊不假設「應該有幾個分頁」：數量由 `SCOPE_SESSION_EXPECT` 傳入，
/// 而網址次序由腳本把 `SEED-URLS` 與 `RESTORE-URLS` 兩行字串直接比對。
/// 用兩份獨立輸出的文字比對，比在程式裡自己跟自己比可信。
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

        // `print` 導向檔案時是 block-buffered，而 SEED 模式**不會正常結束**
        // （要等外面的 `kill -9`）—— 被 SIGKILL 殺掉的進程沒有機會 flush，
        // 外面等到超時，而資料庫其實已經寫好了。第一版就是這樣：檔案有
        // 53KB 的 WAL，日誌卻只有兩行。改成無緩衝。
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
        // 用 `DispatchQueue` 而不是 `Timer`：這裡的 closure 會捕捉區域變數
        // （controller、期望值），而 `Timer` 的 block 在 Swift 6 之下是
        // `@Sendable`，捕捉 `@MainActor` 隔離的值會被攔下來。
        // 同一件事本專案其他診斷檯也是這樣寫。
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated { body() }
        }
    }

    // 輪詢狀態放在 static 而不是區域變數：區域函式（遞歸）不是 Sendable，
    // 傳進 `after` 會編不過。這裡同時只有一個輪詢在跑，用 static 槽位
    // 也順便保證「上一次的超時檢查不會與下一次打架」。
    private static var pollCondition: (@MainActor () -> Bool)?
    private static var pollBody: (@MainActor () -> Void)?
    private static var pollDeadline = Date()

    /// 等到條件成立，或者等到超時（超時也照跑，讓後面的斷言自己紅）。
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
            // 條件一定要再叫一次 `findController()`：static 的 `controller`
            // 是在下面才賦值的，這裡讀它永遠是 nil —— 第一版就是這樣，
            // 結果每一次都要等滿 20 秒超時才開始跑（而超時那條路照樣會
            // 繼續，所以症狀只是「很慢」，不是「壞了」）。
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

    /// 開 N 個分頁、把 active 設在中間、寫入會話，然後**繼續活著**等外面殺。
    private static func seed() {
        guard let controller else { return finish() }

        // 真實檔案 + 不同 query：每一個分頁的網址都不同，而且 `file:` 是可恢復的
        // scheme。用 `about:blank#n` 也可以，但那個測不出「標題有沒有存對」。
        let base = Bundle.main.url(forResource: "selftest", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-session-seed.html")
        // C6：可以叫其中一個分頁用「夠長、捲得動」的本地頁。
        // 位置一定要是指數 2（＝下面 active 那一個）—— 只有 active 分頁在
        // 重啟時真的載入，其餘是休眠表面，它們的位置要等到被切到才套用。
        let tallIndex = ProcessInfo.processInfo.environment["SCOPE_SESSION_TALL"] != nil ? 2 : -1
        let tallURL = tallPageURL()
        let urls = (0..<seedCount).map { index -> URL in
            index == tallIndex ? tallURL : URL(string: base.absoluteString + "?seed=\(index)")!
        }
        // 先回到空白狀態：啟動時本來就有一個分頁（或上一次的會話）。
        controller.debugCloseAllTabs()
        controller.debugOpenTabs(urls: urls)

        poll(until: { controller.debugTabs.count == seedCount }) {
            // 讓標題載入完成再寫（標題是「有沒有真的存到」的證據之一）。
            after(1.5) {
                let middle = min(2, controller.debugTabs.count - 1)
                controller.debugActivate(index: middle)

                guard let target = ProcessInfo.processInfo.environment["SCOPE_SESSION_SEED_SCROLL"]
                        .flatMap(Double.init) else {
                    finishSeed(controller: controller, middle: middle, expectedScroll: nil)
                    return
                }
                // 捲到指定位置，然後**等節流回報**（300ms）才寫入。
                //
                // 不等就會寫到 0：位置不是「問引擎拿」的，而是頁面自己回報的
                // （⌘Q 那一條路上引擎已經關了，所以產品的寫入一定是讀 registry）。
                controller.debugApplyScroll(toY: target, at: middle) { value in
                    // 再等節流回報（300ms）一次：`applyScroll` 回的是**讀回值**，
                    // 而寫入用的是 registry（頁面自己回報的那一份）。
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

    /// 一個夠長、捲得動的本地頁。
    ///
    /// 檔名固定、放在系統暫存目錄：SEED 與 RESTORE 是**兩個進程**，它們要
    /// 指著同一個檔案，否則「恢復之後網址一樣」那一條會紅在一個與位置無關
    /// 的地方（而那個紅看起來像「會話沒有存對」）。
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
        // **寫入之前**驗一次「快照裡的位置」。這一條是為了不讓下面那兩條
        // （頁面讀回、跨進程恢復）互相掩護：頁面讀回證明「頁面捲到了」，
        // 而這裡證明「我們記住了」—— 少了它，一個「監聽器沒有裝」的實作
        // 會在這一步全綠，要到**下一個進程**才紅，而那個紅看起來像
        // 「會話沒有存對」。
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

        // 只有 active 有真引擎 —— 這一條就是 SPEC §8.2 的可量測版本。
        check(controller.debugRealSurfaceCount == 1,
              "只有 1 個分頁有真引擎（現在 \(controller.debugRealSurfaceCount)）")
        // 用**期望值**而不是 `tabs.count - 1`：後者在「只恢復到 1 個分頁」時
        // 是 0 == 0，會通過 —— 那是空集合上的真，控制組實驗就是這樣抓住它的
        // （忽略會話那一輪，這條照樣 PASS）。
        let expectedHibernated = max((expectedCount > 0 ? expectedCount : tabs.count) - 1, 0)
        check(controller.debugHibernatedCount == expectedHibernated,
              "其餘 \(expectedHibernated) 個休眠（現在 \(controller.debugHibernatedCount)）")

        // C6：跨重啟的捲動位置。**要等它驗完才可以切分頁** —— 下面那一段
        // 會切到休眠分頁，切換本身會令 active 換人，而位置是綁在 active 上的。
        // 第一版是「位置驗證」與「after(1.5) 那一段」並行，結果量到一半
        // active 已經換了，而 `finish()` 在輪詢回來之前就把它終止掉 ——
        // 兩條位置斷言**完全沒有跑**，整套照樣 PASS（破壞實驗抓到的）。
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

    /// 重開之後的例行檢查：renderer 數、active 分頁真的載入、切一個休眠分頁。
    ///
    /// 抽出來的理由不是整齊：C6 把「驗位置」插在它前面，而位置是非同步的
    /// （要等載入完成才套用）。兩段寫在同一個函式裡就是並行執行，而並行的
    /// 後果是「切分頁」那一步在位置驗完之前就把 active 換掉。
    private static func verifyRenderersAndHydrate(controller: BrowserWindowController,
                                                  tabs: [BrowserWindowController.DebugTabInfo],
                                                  activeIndex: Int?) {
        // 休眠分頁不應該有 renderer。CEF 會留一個 spare，所以「少於分頁數」
        // 才是可靠的斷言；絕對數字會隨版本變。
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

            // 點一個休眠分頁 → 它才載入。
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

                    // 寫回去，令下一次啟動仍然看到同一份（除錯時很方便）。
                    controller.debugFlushSession(cleanExit: false)
                    finish()
                }
            }
        }
    }

    // MARK: - MIGRATE（v1 → v2）

    /// 由**外面**造的 v1 資料庫（真的舊版 DDL）→ 這個 build 開啟之後。
    ///
    /// 這一支只讀「另一條連線」看到的東西，不看 UI：遷移是資料層的事，
    /// 而 UI 那一層的分頁數會受 `SCOPE_SESSION_OFF` 之類的設定影響。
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
        // 只讀版本，**不開啟**備份：開啟會把它也遷移成 v2，那份證據就沒有了。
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

    /// 版本比這個 build 新 → 拒絕開啟、當作沒有會話。
    ///
    /// 「當作沒有會話」的具體行為是開一個新分頁；而那個資料庫**不可以**
    /// 被改動（包括版本號）—— 否則下一次啟動會「成功」開啟一個它其實
    /// 不理解的資料庫，然後用舊 schema 的理解去寫它。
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

    /// 輪詢 active 分頁的 `window.scrollY`，直到它對上（或者超時）。
    ///
    /// 不能只讀一次：位置是在**載入完成之後**才套用的（`pageDidFinishLoading`
    /// → `applyScroll`），而那個「完成」比 `RESTORE` 開始時可能還晚。
    private static var scrollPollExpected: Double = 0
    private static var scrollPollIndex = 0
    private static var scrollPollDeadline = Date()
    private static var scrollPollBody: (@MainActor () -> Void)?

    /// 輪詢要用 static 槽位而不是區域遞歸函式：`after` 的參數是
    /// `@MainActor @Sendable`，而區域函式不是 Sendable（同一件事
    /// `poll(until:)` 的註解已經記過）。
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

    /// 資料庫裡那一個分頁的 `scroll_y` 對不對（不經 live tab）。
    ///
    /// 這一條與上面那條**分開**：上面證明「畫面上捲到了」，這裡證明
    /// 「那個位置真的跨進程傳過來」。兩者可以一條綠一條紅（例如寫入時
    /// 位置還沒回報），而那種情況只看畫面的話完全看不出來。
    private static func verifyStoredScroll(expected: Double, controller: BrowserWindowController) {
        // **先寫一次，再讀。**
        //
        // 會話的寫入是節流的（5 秒 debounce），所以「讀資料庫」本身在驗一件
        // 與時間有關的事。C7 的回歸就是這樣紅的：機器忙，頁面 16 秒才載完，
        // 而 5 秒那次自動寫入已經把 0 寫進去（還原未完成）。真正要驗的是
        // 「我們會寫下去的那份快照對不對」，所以先 flush 再讀 —— 這一條
        // 才不會因為「剛好還未寫」而紅，也不會因為「種子本來就是 3000」
        // 而假綠（C6 的教訓：空集合上的真）。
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

    /// 同一個進程內：寫入 → **另一條連線**讀回 → 對比。
    ///
    /// 這一條證明的是「資料真的落到磁碟」而不是「記憶體裡的物件還在」。
    /// 跨進程的恢復由 SEED + kill -9 + RESTORE 驗。
    private static func roundTrip() {
        guard let controller else { return finish() }
        let path = controller.debugSessionPath
        print("會話往返測試：\(path)")
        if let override = ProcessInfo.processInfo.environment["SCOPE_SESSION_PATH"] {
            // 用排定的暫存檔時不驗預設路徑 —— 但要說出來，免得看起來像漏了。
            note("使用 SCOPE_SESSION_PATH 覆寫：\(override)")
        } else {
            check(path.hasSuffix("Scope/Default/session.db"),
                  "資料庫在 ~/Library/Application Support/Scope/Default/session.db")
        }
        check(controller.debugSessionSchemaVersion == SessionStore.schemaVersion,
              "schema 版本是 \(SessionStore.schemaVersion)（現在 \(controller.debugSessionSchemaVersion.map(String.init) ?? "nil")）")

        // 由**已知狀態**開始：先關掉全部分頁，再開 4 個。
        //
        // 第一版假設「啟動時剛好有 1 個分頁」，於是開了 4 個就等於 5。但 2m
        // 這一段是開著會話的（`SCOPE_SESSION_OFF=0`）：使用者的資料庫裡有幾個
        // 分頁，啟動就有幾個 —— 實際遇到 5 個，於是總數變成 9，四條斷言一起紅。
        // 這與 C4 種子那一次（`SEED-READY count=6`）是同一個病：假設了啟動狀態。
        controller.debugCloseAllTabs()
        let base = Bundle.main.url(forResource: "selftest", withExtension: "html")
            ?? URL(fileURLWithPath: "/tmp/scope-session-test.html")
        // 第 3 個分頁用長頁：這一節要驗「位置有沒有跟著自動寫入走」。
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

                // **不呼叫 flush**：等節流自己寫。
                //
                // 這一條是 C4 唯一覆蓋「五秒自動寫入」的斷言 —— 其他模式
                // （seed／restore）全部靠明確 `flush`，所以第一版的
                // `Timer` 根本沒有響，整套測試照樣全綠。使用者遇到的會是
                // 「用了半小時，crash 之後一個分頁都沒有」。
                //
                // C6：先捲到一個位置再等 —— 這樣同一條路徑同時證明
                // 「自動寫入會帶位置」，而不是只有明確 flush 才會。
                controller.debugApplyScroll(toY: scrollTarget, at: 2) { applied in
                after(0.8) {
                // 等的是「**寫入包含位置**的那一次」，不是「第一次寫入」。
                //
                // C7 的回歸在負載 7.8 的時候紅在這裡：五秒寫入排在
                // `applyScroll` 完成之前（頁面 16 秒才載完），於是第一次
                // 寫入的內容是 0，而舊的條件（saveCount 一變就讀）就停了。
                // 修完 `noteScrollReport → noteChange` 之後，位置本身會令
                // 寫入再排一次，所以「等到磁碟上是 3000」是有意義的等待，
                // 不是放寬斷言 —— 逾時之後下面照樣讀一次並報實際值。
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
                    // 另一個連線：不共用任何記憶體狀態。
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
