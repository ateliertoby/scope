import AppKit
import Browser
import CEFContent

/// 把目前的觀測資料寫成一份可以離開這個 app 的檔案（M2 C4）。
///
/// 為什麼獨立一個檔案而不是塞進 controller：匯出有三件事要一起正確 ——
/// 建文件、決定格式、寫檔 —— 而它們都可以在沒有視窗的情況下發生
/// （`SCOPE_EXPORT_REPORT` 就是這樣用的）。混在視窗生命週期裡，
/// 「跑得起來但報告是空的」會變得很難發現。
@MainActor
enum ReportExport {

    /// 匯出報告每個分頁列幾個來源。
    ///
    /// 面板用 12（看得出「這頁在跟誰說話」），匯出用 5 —— 計劃 §3 寫死的。
    /// 兩個數字不同是刻意的：報告是給人貼進 issue／對照用的，太長沒人看。
    static let originsPerTab = 5

    /// 由 feed 的最新一份快照建文件。`nil` = 還沒有任何樣本。
    static func document(from feed: ObservationFeed) -> ReportDocument? {
        guard let snapshot = feed.latest else { return nil }
        let metadata = ReportDocument.Metadata(
            generatedAt: Date(),
            engine: Observation.engineVersion,
            samplingSeconds: feed.samplingSeconds,
            samples: feed.tickCount
        )
        // CPU 中位數由 feed 的 60 樣本環算出來。對照 Chrome 用的是這個數字，
        // 不是瞬時值（計劃 §8 先寫死方法，才不會臨場挑一個對自己有利的量法）。
        var summaries: [UUID: ReportDocument.CPUSummary] = [:]
        for tab in snapshot.resources.tabs {
            let samples = feed.cpuSampleCount(for: tab.id)
            guard samples > 0 else { continue }
            summaries[tab.id] = ReportDocument.CPUSummary(
                medianPercent: feed.cpuMedian(for: tab.id),
                samples: samples
            )
        }
        return ReportDocument.build(
            resources: snapshot.resources,
            network: snapshot.network.limited(toOrigins: originsPerTab),
            metadata: metadata,
            // browser process 自己的用量。與分頁分開報：它的增長意味著
            // **我們的程式碼**泄漏，helper 的增長才是網頁的問題。
            browserFootprintBytes: ProcessSampler.ownFootprint().footprint,
            cpuSummaries: summaries
        )
    }

    /// 寫檔。格式由副檔名決定：`.json` → JSON，其餘 → Markdown。
    ///
    /// 為什麼用副檔名而不是兩個選單項：使用者選完位置就知道自己要什麼格式，
    /// 而兩個選單項會令選單變長、還要解釋兩者差別。副檔名是本來就要打的字。
    @discardableResult
    static func write(_ document: ReportDocument, to url: URL) throws -> URL {
        let isJSON = url.pathExtension.lowercased() == "json"
        let data: Data
        if isJSON {
            data = try document.json()
        } else {
            data = Data(document.markdown().utf8)
        }
        try data.write(to: url, options: .atomic)

        let issues = document.privacyIssues(homeDirectory: NSHomeDirectory())
        if issues.isEmpty {
            print("[report] 已寫出 \(url.path)（\(data.count) bytes，隱私掃描乾淨）")
        } else {
            // 寫出去了但大聲講：一份含泄漏的報告比沒有報告更危險。
            print("[report] ⚠️ \(url.path) 有 \(issues.count) 個隱私問題：")
            for issue in issues {
                print("[report]   - \(issue)")
            }
        }
        return url
    }

    /// 預設檔名。
    static func suggestedFilename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "scope-observability-\(formatter.string(from: now)).md"
    }

    // MARK: - 診斷用

    /// `SCOPE_EXPORT_REPORT=/path` —— 開機後 N 秒（`SCOPE_EXPORT_AFTER`，預設 30）
    /// 自動匯出。
    ///
    /// 為什麼需要它：`⌘⇧S` 在自動化裡送不到（要 Accessibility 權限），而
    /// 「匯出一份真報告」是 C4 的產物，不是斷言。有了這條路徑，
    /// `scripts/report.sh` 就可以一條命令產出 `docs/reports/` 裡的檔案。
    static func scheduleIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["SCOPE_EXPORT_REPORT"],
              !path.isEmpty else { return }
        let delay = Double(ProcessInfo.processInfo.environment["SCOPE_EXPORT_AFTER"] ?? "") ?? 30
        let quitAfter = ProcessInfo.processInfo.environment["SCOPE_EXPORT_QUIT"] != nil

        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                // 失敗也要照樣退出。
                //
                // 第一版在三條失敗路徑上直接 `return`，於是
                // `SCOPE_EXPORT_REPORT=… SCOPE_EXPORT_QUIT=1` 在「沒有樣本」時
                // 會留在這裡直到外面的 timeout 把它殺掉 —— 而 log 看起來像
                // 「跑到一半卡住」，不像「匯出被拒絕」。兩者要查的地方完全不同。
                // 區域函式**不會**繼承外層 closure 的 actor 隔離（巢狀 func 是
                // 獨立的宣告），所以要自己標 `@MainActor` —— 否則 `NSApp.terminate`
                // 會報 “call to main actor-isolated instance method in a
                // synchronous nonisolated context”，而那段訊息完全沒提到區域函式。
                @MainActor func finish() {
                    if quitAfter {
                        NSApp.terminate(nil)
                    }
                }

                guard let controller = NSApp.windows
                    .compactMap({ $0.windowController as? BrowserWindowController })
                    .first else {
                    print("[report] 找不到視窗，無法匯出")
                    return finish()
                }
                guard let document = document(from: controller.observation) else {
                    print("[report] 還沒有樣本，無法匯出（等久一點再試）")
                    return finish()
                }
                do {
                    try write(document, to: URL(fileURLWithPath: path))
                    // 同一份文件再寫一個格式（`SCOPE_EXPORT_JSON`）。
                    // **一定要用同一份 document**：分兩次跑會得到兩組不同的數字
                    // （中間隔了幾十秒），而兩份「同一次觀測」的檔案不一致，
                    // 是最難解釋的一種不一致。
                    if let jsonPath = ProcessInfo.processInfo.environment["SCOPE_EXPORT_JSON"],
                       !jsonPath.isEmpty {
                        try write(document, to: URL(fileURLWithPath: jsonPath))
                    }
                } catch {
                    print("[report] 寫檔失敗：\(error)")
                }
                print("[report] 統計：\(document.tabs.count) 個分頁、"
                      + "\(document.network.totalRequests) 條請求、"
                      + "取樣 \(String(format: "%.0f", document.metadata.samplingSeconds)) 秒")
                finish()
            }
        }
    }
}
