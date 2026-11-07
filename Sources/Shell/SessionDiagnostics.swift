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
                || env["SCOPE_SESSION_TEST"] != nil else { return }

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
        let urls = (0..<seedCount).map { index in
            URL(string: base.absoluteString + "?seed=\(index)")!
        }
        // 先回到空白狀態：啟動時本來就有一個分頁（或上一次的會話）。
        controller.debugCloseAllTabs()
        controller.debugOpenTabs(urls: urls)

        poll(until: { controller.debugTabs.count == seedCount }) {
            // 讓標題載入完成再寫（標題是「有沒有真的存到」的證據之一）。
            after(1.5) {
                let middle = min(2, controller.debugTabs.count - 1)
                controller.debugActivate(index: middle)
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
        }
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
        let urls = (0..<5).map { URL(string: base.absoluteString + "?roundtrip=\($0)")! }
        controller.debugOpenTabs(urls: urls)

        poll(until: { controller.debugTabs.count == 5 }) {
            after(1.2) {
                controller.debugActivate(index: 2)
                let savesBefore = controller.debugSessionSaveCount

                // **不呼叫 flush**：等節流自己寫。
                //
                // 這一條是 C4 唯一覆蓋「五秒自動寫入」的斷言 —— 其他模式
                // （seed／restore）全部靠明確 `flush`，所以第一版的
                // `Timer` 根本沒有響，整套測試照樣全綠。使用者遇到的會是
                // 「用了半小時，crash 之後一個分頁都沒有」。
                poll(until: { controller.debugSessionSaveCount > savesBefore }, timeout: 15) {
                check(controller.debugSessionSaveCount > savesBefore,
                      "不用指令：節流自己寫了一次（\(savesBefore) → \(controller.debugSessionSaveCount)）")
                if let onDisk = try? SessionStore(path: path).load() {
                    check(onDisk.tabs.count == 5, "磁碟上已經是 5 個分頁（靠自動寫入）")
                    check(onDisk.tabs.map(\.isActive) == controller.debugTabs.map(\.isActive),
                          "自動寫入的 active 也對")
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
