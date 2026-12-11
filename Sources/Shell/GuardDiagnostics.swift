import Browser
import Content
import Foundation

/// 七個休眠守衛。每段先驗前提，再驗「理由就是它」，最後解除條件驗「真的會休眠」——
/// 少了對照，一個永遠不休眠的實作會全綠。
extension HibernationDiagnostics {

    /// 七段互相獨立，各自開分頁、各自收。
    static func runGuards2(_ done: @escaping () -> Void) {
        guard let base = guardBase() else {
            check(false, "守衛：SCOPE_GUARD_BASE 沒有設定（需要一個支援 POST 與延遲的本地伺服器）")
            return done()
        }
        let fg = writePage("guard-foreground.html", background: "rgb(245,245,245)", title: "Guard FG")

        // `SCOPE_GUARD_ONLY=dialog` 只跑一段。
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

    /// 開兩個分頁，測試分頁仍然在前台；呼叫者設好守衛條件之後才叫 `background`。
    /// 次序不可以反：門檻是 0 秒，乾淨的背景分頁一個掃描週期內就會被休眠。
    /// `waitLoading == false` 給永遠載不完（`/slow`）或卡在 `alert()`（`dialog.html`）的頁用。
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

    /// 反覆問一句 JS，直到答案等於 `expected`：載入完成後的第一個 `ExecuteJavaScript` 可能會被丟掉。
    /// 引擎會包成 `String(<expr>)`，所以必須是單一表達式，多句要寫成 IIFE。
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

    static func expectSlept(_ label: String, timeout: TimeInterval = 15,
                            then: @escaping () -> Void) {
        guard let c = controller else { return }
        poll(timeout: timeout, until: { c.debugDormantCount >= 1 }, then: { ok in
            check(ok, "守衛對照：\(label) → 背景分頁休眠了")
            then()
        })
    }

    // MARK: - 1. 有媒體在播

    /// 用 `canvas.captureStream()` 造一個在播的 `<video>`：
    /// 有聲 mp4 會被 autoplay 政策攔住，而 canvas 串流不受限制，`muted` 仍是 false。
    static func mediaGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "media.html")) { _ in
            c.debugProbeEngineGuards(at: 1) { answers in
                check(answers.playingMedia == .unsafe,
                      "前提：canvas 串流真的在播（現在 \(answers.playingMedia.rawValue)）")
                // `paused` 與 `readyState` 分得開「play() 被攔」與「串流沒有畫面」。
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

    /// 一定要用真的按鍵：守衛靠 `input` 事件分辨「人打的」與「程式寫的」。
    static func formGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "form.html")) { _ in
            c.debugActivate(index: 1)
            // 監聽器裝好之前打的字不會被記錄，所以先確認它在。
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
            // 走真的 `DownloadCenter.begin`，與 CEF 回報同一條路。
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

    /// 12 秒才回應的頁，不等載完就切走。
    /// 要夠慢：`browserIdentifier` 在 renderer 起動前是 0，太快回應就驗不到「載入中」。
    static func loadingGuard(fg: URL, base: URL, then: @escaping () -> Void) {
        guard let c = controller else { return }
        prepare(fg: fg, bg: page(base, "slow"), waitLoading: false) { _ in
            // `isBusyLoading` 包括「已排導航但第一個載入事件還沒到」。
            let busy = c.debugTabs.last?.isBusyLoading ?? false
            check(busy, "前提：慢頁仍在載入（isBusyLoading=\(busy)）")
            background {
                expectKept(.loading, "頁面仍在載入", seconds: 2) {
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
                                    // 對照：同一個內容改用 GET 載入 → 可以休眠。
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

    /// 提交表單並確認到了結果頁。要重試：載入後的第一個 `ExecuteJavaScript` 可能會被丟掉。
    /// 用標題等導航，不用 `isLoading`：它在提交與新頁開始載入之間會短暫回到 false。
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
        // `alert()` 在 parse 階段阻塞頁面，所以不可以等載入完成。
        prepare(fg: fg, bg: page(base, "dialog.html"), waitLoading: false) { _ in
            poll(timeout: 10, until: { c.debugJSDialog(at: 1).open }, then: { opened in
                let state = c.debugJSDialog(at: 1)
                check(opened, "前提：alert 的對話盒真的彈出來了（open=\(state.open)）")
                if !opened {
                    // 分清楚是 `load` 沒有 fire、`alert` 被吞掉，還是分頁已經休眠。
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
