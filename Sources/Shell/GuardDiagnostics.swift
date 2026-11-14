import Browser
import Content
import Foundation

/// M3 C5：七個守衛，每一個都要有「它自己攔住」與「它放手之後會休眠」兩條。
///
/// ## 為甚麼每條都要一個對照
///
/// 「沒有休眠」是一件很容易假裝成功的事：任何一個守衛答不出來、門檻還沒到、
/// 掃描根本沒有跑，都會得到同一個結果。所以每一條守衛測試都必須同時驗
/// **理由就是它**（`keepReason == .guardBlocked(<它>, .unsafe)`）與
/// **把它解決之後真的會休眠**。少了後者，一個「永遠不休眠」的實作會全綠。
///
/// ## 為甚麼每一段都先驗「前提」
///
/// 「有影片在播」如果其實沒有播，那條斷言會因為另一個原因通過 ——
/// 這是 C4 吃過的虧（`didFinishLoad` 之後截圖截到淡入中的頁，而所有
/// 「有圖」的斷言都是綠的）。所以每一段都先問一次引擎「現在的狀態是不是
/// 我以為的那個」，那個前提不過，後面的「沒有休眠」就不算數。
extension HibernationDiagnostics {

    /// 七段，逐段獨立（每段自己開分頁、自己收）。
    static func runGuards2(_ done: @escaping () -> Void) {
        guard let base = guardBase() else {
            check(false, "守衛：SCOPE_GUARD_BASE 沒有設定（需要一個支援 POST 與延遲的本地伺服器）")
            return done()
        }
        let fg = writePage("guard-foreground.html", background: "rgb(245,245,245)", title: "Guard FG")

        // 診斷用：`SCOPE_GUARD_ONLY=dialog` 只跑一段（開發時省時間）。
        switch ProcessInfo.processInfo.environment["SCOPE_GUARD_ONLY"] {
        case "media": return mediaGuard(fg: fg, base: base) { done() }
        case "form": return formGuard(fg: fg, base: base) { done() }
        case "download": return downloadGuard2(fg: fg, base: base) { done() }
        case "find": return findGuard2(fg: fg, base: base) { done() }
        case "loading": return loadingGuard(fg: fg, base: base) { done() }
        case "post": return postGuard(fg: fg, base: base) { done() }
        case "dialog": return dialogGuard(fg: fg, base: base) { done() }
        default: break
        }

        mediaGuard(fg: fg, base: base) {
            formGuard(fg: fg, base: base) {
                downloadGuard2(fg: fg, base: base) {
                    findGuard2(fg: fg, base: base) {
                        loadingGuard(fg: fg, base: base) {
                            postGuard(fg: fg, base: base) {
                                dialogGuard(fg: fg, base: base) {
                                    check(controller?.debugGuardProbeOverruns == 0,
                                          "守衛：探測沒有整體逾時過（現在 \(controller?.debugGuardProbeOverruns ?? -1) 次）")
                                    done()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 影片元素的狀態（前提不成立時用來講清楚為甚麼）。
    private static let mediaStateExpression =
        "['paused='+v.paused,'ready='+v.readyState,'muted='+v.muted,"
        + "'tracks='+(v.srcObject? v.srcObject.getVideoTracks().length : -1),"
        + "'pausedCount='+document.querySelectorAll('video,audio').length].join(' ')"

    private static func guardBase() -> URL? {
        guard let raw = ProcessInfo.processInfo.environment["SCOPE_GUARD_BASE"],
              let url = URL(string: raw) else { return nil }
        return url
    }

    private static func page(_ base: URL, _ name: String) -> URL {
        base.appendingPathComponent(name)
    }

    // MARK: - 共用的三段手勢

    /// 開兩個分頁，**測試分頁仍然在前台**。呼叫者要在這裡設好守衛條件，
    /// 然後自己叫 `background` 讓它離開前台。
    ///
    /// 為甚麼次序一定要這樣（C5 第一版就是錯的）：休眠門檻是 0 秒、掃描是
    /// 0.3 秒，所以一個「乾淨」的背景分頁在切走之後**一個掃描週期內**就會
    /// 被休眠。第一版在切走之後才去開 find bar／開始下載，結果每一條守衛都
    /// 紅在同一個地方：分頁已經變成 snapshot，而理由是 nil —— 那時量到的
    /// 是「太遲」，不是「守衛失效」。
    ///
    /// `waitLoading == false` 是給兩種頁用的：一種是永遠載不完（`/slow`），
    /// 一種是 `alert()` 卡在 parse 階段（`dialog.html`）—— 兩者的
    /// `didFinishLoad` 都要等很久或者永遠不來。
    static func prepare(fg: URL, bg: URL, waitLoading: Bool = true,
                        then: @escaping (UUID) -> Void) {
        guard let c = controller else { return }
        c.debugCloseAllTabs()
        c.debugOpenTabs(urls: [fg])
        waitUntilLoaded(count: 1) {
            c.debugOpenTabs(urls: [bg])
            poll(timeout: 25, until: {
                let tabs = c.debugTabs
                guard tabs.count == 2, tabs[1].browserIdentifier != 0 else { return false }
                return waitLoading ? !tabs[1].isLoading : true
            }, then: { ok in
                if !ok { check(false, "準備：測試分頁建立了（現在 \(c.debugTabs.count) 個）") }
                after(0.3) {
                    guard let id = c.debugHibernationTabs.last?.id else {
                        return check(false, "準備：取不到測試分頁的 id")
                    }
                    then(id)
                }
            })
        }
    }

    /// 診斷裡每一句 JS 都必須是**單一表達式**。
    ///
    /// 引擎那一層把它包成 `String(<expr>)`，所以 `a(); b()` 是語法錯誤、
    /// 回覆會是 `__ERR__...`（而它在舊的介面上變成 nil，看起來像逾時）。
    /// 多句一律寫成 IIFE：`(function(){ a(); return 'ok' })()`。
    ///
    /// 反覆問一句 JS，直到答案等於 `expected`（最多 `timeout` 秒）。
    ///
    /// 為甚麼不能問一次就信：C4 實測「載入完成之後的第一個
    /// `ExecuteJavaScript` 會被丟掉」，而這裡問的兩件事（監聽器裝好了沒有、
    /// 表單有沒有真的收到字）都**必須是確定的**才可以用來當前提。
    static func waitFor(_ expression: String, equals expected: String,
                        at index: Int, timeout: TimeInterval = 8,
                        then: @escaping (Bool) -> Void) {
        guard let c = controller else { return then(false) }
        let deadline = Date().addingTimeInterval(timeout)
        func attempt() {
            c.debugEvaluate(at: index, expression: expression) { raw in
                if raw == expected { return then(true) }
                if Date() > deadline { return then(false) }
                after(0.2, attempt)
            }
        }
        attempt()
    }

    /// 把測試分頁切到背景（`fg` 接手前台）。
    static func background(_ next: @escaping () -> Void) {
        guard let c = controller else { return }
        c.debugActivate(index: 0)
        after(0.3, next)
    }

    /// 守衛不放行：理由必須是它，而且觀察 `seconds` 秒都不可以休眠。
    static func expectKept(_ guardName: HibernationGuard,
                           _ label: String,
                           seconds: TimeInterval = 2.5,
                           then: @escaping () -> Void) {
        guard let c = controller else { return }
        poll(timeout: 10, until: {
            c.debugHibernationTabs.contains { $0.keepReason == .guardBlocked(guardName, .unsafe) }
        }, then: { matched in
            let reasons = c.debugHibernationTabs.map {
                "\($0.title.prefix(12))=\($0.keepReason.map { $0.summary } ?? "-")/\($0.surfaceKind)"
            }
            check(matched, "守衛：\(label) —— 理由就是 \(guardName.rawValue)（現在 \(reasons.joined(separator: " "))）")
            poll(timeout: seconds, until: { c.debugDormantCount > 0 }, then: { slept in
                check(!slept, "守衛：\(label) —— 觀察 \(String(format: "%.1f", seconds)) 秒都沒有被休眠")
                then()
            })
        })
    }

    /// 對照：條件解除之後，同一個分頁要休眠。
    static func expectSlept(_ label: String, timeout: TimeInterval = 15,
                            then: @escaping () -> Void) {
        guard let c = controller else { return }
        poll(timeout: timeout, until: { c.debugDormantCount >= 1 }, then: { ok in
            check(ok, "守衛對照：\(label) → 背景分頁休眠了")
            then()
        })
    }

    // MARK: - 1. 有媒體在播

    /// 用 `canvas.captureStream()` 造一個真的在播的 `<video>`。
    ///
    /// 為甚麼不是 `<video autoplay src="...mp4">`：Chromium 的 autoplay
    /// 政策會攔下有聲自動播放（需要使用者手勢），於是「影片在播」這個前提
    /// 根本不會成立，而測試會紅在一個與守衛無關的地方。canvas 串流沒有
    /// 音軌，不受那個政策限制，而它的 `muted` 是 `false` —— 剛好落在守衛
    /// 的判定條件裡。
    static func mediaGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "media.html")) { _ in
            c.debugProbeEngineGuards(at: 1) { answers in
                check(answers.playingMedia == .unsafe,
                      "前提：canvas 串流真的在播（現在 \(answers.playingMedia.rawValue)）")
                // 前提不成立時要說得出為甚麼：`paused` 與 `readyState` 分得開
                // 「政策攔住了 play()」與「串流沒有出畫面」。
                c.debugEvaluate(at: 1, expression: mediaStateExpression) { state in
                    print("  [hib] 影片狀態：\(state ?? "nil")")
                    background {
                        expectKept(.playingMedia, "有影片在播") {
                            c.debugActivate(index: 1)
                            c.debugEvaluate(at: 1, expression: "(function(){document.getElementById('v').pause();return 'ok'})()") { _ in
                                after(0.3) {
                                    c.debugActivate(index: 0)
                                    expectSlept("影片暫停之後") { then() }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 2. 未提交的表單

    /// **用真的按鍵**，不是 `el.value = "..."`。
    ///
    /// 那個分別就是這條守衛的全部：它靠 `input` 事件分辨「人打的」與
    /// 「程式寫的」。假造事件等於在驗一個不存在的東西。
    static func formGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "form.html")) { _ in
            c.debugActivate(index: 1)
            // 監聽器是「頁面載入完成」那一刻裝上的（`installFormWatch`）。
            // 在它裝好之前打的字不會被記錄 —— 那正是這一條要驗的分界，
            // 所以先確認它真的在。
            waitFor("String(document.__scopeFormWatch === 1)", equals: "true", at: 1) { armed in
                check(armed, "前提：表單監聽器已經裝上（在載入完成時裝）")
                c.debugEvaluate(at: 1, expression: "(function(){document.getElementById('t').focus();return 'ok'})()") { _ in
                    after(0.2) {
                    c.debugSendText("scope", at: 1)
                    after(0.6) {
                        c.debugEvaluate(at: 1, expression: "document.getElementById('t').value") { raw in
                            check(raw == "scope", "前提：真的打到字（現在 \(raw ?? "nil")）")
                                background {
                                    expectKept(.unsubmittedForm, "表單打了字未提交") {
                                        c.debugActivate(index: 1)
                                        c.debugEvaluate(at: 1,
                                                        expression: "(function(){document.getElementById('t').value='';return 'ok'})()") { _ in
                                            after(0.3) {
                                                c.debugActivate(index: 0)
                                                expectSlept("清空之後") { then() }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3. 下載中

    static func downloadGuard2(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "plain.html")) { id in
            // 走真的 `DownloadCenter.begin`（與 CEF 回報時同一條路），
            // 所以守衛讀到的東西與真下載一模一樣（C3 已用同一個手法）。
            let downloadID = c.debugBeginFakeDownload(tabID: id)
            background {
                expectKept(.activeDownload, "下載中") {
                    c.debugEndFakeDownload(id: downloadID)
                    expectSlept("下載結束之後") { then() }
                }
            }
        }
    }

    // MARK: - 4. find bar

    static func findGuard2(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "plain.html")) { _ in
            c.debugActivate(index: 1)
            c.debugShowFindBar()
            c.debugTypeInFindBar("scope")
            after(0.4) {
                background {
                    expectKept(.findBar, "find bar 開著") {
                        c.debugActivate(index: 1)
                        c.debugCloseFindBar()
                        c.debugActivate(index: 0)
                        expectSlept("find bar 關掉之後") { then() }
                    }
                }
            }
        }
    }

    // MARK: - 5. 仍在載入

    /// 12 秒才回應的頁。**不等它載完**就切走 —— 這一條驗的正是那個狀態。
    ///
    /// 為甚麼要 12 秒而不是 6 秒：新分頁的第一個 renderer 起動要幾百毫秒，
    /// 而 `browserIdentifier` 在那之前是 0（不是候選）。若慢頁在瀏覽器
    /// 建立之前就回應完，這一條驗到的是「已載入完成的分頁」，而它當然
    /// 會休眠 —— 那條紅與守衛無關。
    static func loadingGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "slow"), waitLoading: false) { _ in
            // `isBusyLoading` ＝ `isLoading` 或者「已排導航但第一個載入
            // 事件還沒到」。兩者都算「引擎正在忙」，而守衛讀的是這個。
            let busy = c.debugTabs.last?.isBusyLoading ?? false
            check(busy, "前提：慢頁仍在載入（isBusyLoading=\(busy)）")
            background {
                expectKept(.loading, "頁面仍在載入", seconds: 2) {
                    // 對照：同一個頁載入完成之後，它應該被休眠。
                    expectSlept("慢頁載入完成之後", timeout: 25) { then() }
                }
            }
        }
    }

    // MARK: - 6. POST 結果頁

    static func postGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "postform.html")) { _ in
            submitPostForm(attempt: 0) { landed in
                check(landed, "準備：POST 之後落在結果頁（現在 \(c.debugTabs.last?.title ?? "nil")）")
                after(0.4) {
                        c.debugProbeEngineGuards(at: 1) { answers in
                            check(answers.postResultPage == .unsafe,
                                  "前提：這一頁真的是 POST 的結果（現在 \(answers.postResultPage.rawValue)）")
                            background {
                                expectKept(.postResultPage, "POST 結果頁") {
                                    // 對照：改成 GET 再載入同一個內容 → 可以休眠。
                                    c.debugActivate(index: 1)
                                    c.debugEvaluate(at: 1, expression: "(function(){location.href='plain.html';return 'ok'})()") { _ in
                                        after(1.2) {
                                            c.debugActivate(index: 0)
                                            expectSlept("改用 GET 之後") { then() }
                                        }
                                    }
                                }
                            }
                        }
                }
            }
        }
    }

    /// 提交表單，並且**確認真的到了結果頁**。
    ///
    /// 為甚麼要重試：載入完成之後的第一個 `ExecuteJavaScript` 會被引擎丟掉
    /// （C4 的發現，這裡是同一件事）。第一版只送一次，結果 `submit()` 根本
    /// 沒有執行，而測試紅在「標題不對」—— 那個訊息指向錯的地方。
    ///
    /// 用標題等導航完成，不用 `isLoading`：提交與新頁開始載入之間它會短暫
    /// 回到 false，用它會等到「提交之前」那一刻。
    static func submitPostForm(attempt: Int, then: @escaping (Bool) -> Void) {
        guard let c = controller else { return then(false) }
        guard attempt < 4 else { return then(false) }
        c.debugEvaluate(at: 1, expression: "(function(){document.getElementById('f').submit();return 'ok'})()") { _ in
            poll(timeout: 5, until: { c.debugTabs.count == 2 && c.debugTabs[1].title == "Guard POST Result" },
                 then: { ok in
                if ok { return then(true) }
                submitPostForm(attempt: attempt + 1, then: then)
            })
        }
    }

    // MARK: - 7. JS 對話盒

    static func dialogGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        // `alert()` 在 parse 階段就阻塞頁面，`didFinishLoad` 要等它被按掉 ——
        // 所以不可以等載入完成。
        prepare(fg: fg, bg: page(base, "dialog.html"), waitLoading: false) { _ in
            poll(timeout: 10, until: { c.debugJSDialog(at: 1).open }, then: { opened in
                let state = c.debugJSDialog(at: 1)
                check(opened, "前提：alert 的對話盒真的彈出來了（open=\(state.open)）")
                if !opened {
                    // 講清楚是哪一種失敗：`load` 沒有 fire、`alert` 被吞掉、
                    // 還是分頁根本已經被休眠（那就連 JS 都問不到）。
                    c.debugEvaluate(at: 1,
                                    expression: "[document.title, document.readyState,"
                                        + "'scripts='+document.scripts.length,"
                                        + "'alerted='+window.__scopeAlerted,"
                                        + "'len='+document.documentElement.outerHTML.length,"
                                        + "'fn='+(typeof scopeProbeAlert),"
                                        + "'head='+String(document.scripts[0].text.slice(0,60))].join(' ')") { raw in
                        print("  [hib] 對話盒沒有出現：\(raw ?? "nil")")
                    }
                }
                check(state.count == 1, "前提：對話盒只出現一次（現在 \(state.count) 次）")
                background {
                    expectKept(.jsDialog, "JS 對話盒開著") {
                        c.debugDismissJSDialog(at: 1)
                        after(0.6) {
                            check(!c.debugJSDialog(at: 1).open, "守衛對照：按掉之後對話盒關了")
                            expectSlept("對話盒按掉之後", timeout: 20) { then() }
                        }
                    }
                }
            })
        }
    }
}
