import AppKit
import Browser
import CEFContent

/// 把目前的觀測資料寫成檔案。不依賴視窗，`SCOPE_EXPORT_REPORT` 也用這一條。
@MainActor
enum ReportExport {

    /// 比面板少：報告是給人貼進 issue 的。
    static let originsPerTab = 5

    /// `nil` = 還沒有任何樣本。
    static func document(from feed: ObservationFeed) -> ReportDocument? {
        guard let snapshot = feed.latest else { return nil }
        let metadata = ReportDocument.Metadata(
            generatedAt: Date(),
            engine: Observation.engineVersion,
            samplingSeconds: feed.samplingSeconds,
            samples: feed.tickCount
        )
        // 用中位數，不是瞬時值。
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
            // browser process 自己的用量，與分頁分開報：它增長代表是**我們的程式碼**泄漏。
            browserFootprintBytes: ProcessSampler.ownFootprint().footprint,
            cpuSummaries: summaries
        )
    }

    /// 格式由副檔名決定：`.json` → JSON，其餘 → Markdown。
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
            // 照樣寫出，但要大聲警告。
            print("[report] ⚠️ \(url.path) 有 \(issues.count) 個隱私問題：")
            for issue in issues {
                print("[report]   - \(issue)")
            }
        }
        return url
    }

    static func suggestedFilename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "scope-observability-\(formatter.string(from: now)).md"
    }

    // MARK: - 診斷用

    /// `SCOPE_EXPORT_REPORT=/path`：開機後 `SCOPE_EXPORT_AFTER` 秒（預設 30）自動匯出。
    static func scheduleIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["SCOPE_EXPORT_REPORT"],
              !path.isEmpty else { return }
        let delay = Double(ProcessInfo.processInfo.environment["SCOPE_EXPORT_AFTER"] ?? "") ?? 30
        let quitAfter = ProcessInfo.processInfo.environment["SCOPE_EXPORT_QUIT"] != nil

        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                // 失敗也要照樣退出，否則腳本會卡到逾時。
                // 區域函式**不會**繼承外層 closure 的 actor 隔離，要自己標 `@MainActor`。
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
                    // `SCOPE_EXPORT_JSON`：再寫一份 JSON。**一定要用同一份 document**，兩個檔的數字才一致。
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
