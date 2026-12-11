import AppKit
import Browser
import CEFContent
import Foundation

/// 下載診斷：用真 app + 真 HTTP 驗檔案大小、同名後綴與取消後的殘骸。
/// 用法：`SCOPE_DOWNLOAD_TEST=3`（引擎啟動後等幾秒），由 `scripts/download-test.sh` 準備其餘環境變數。
@MainActor
enum DownloadDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0

    private static var base: URL?
    private static var expectedSize: Int64 = 0
    private static var slowCancelAfter: Int64 = 1_048_576

    private static var stage = 0
    private static var stageStarted = Date()
    private static var poller: Timer?
    private static var heartbeat: Heartbeat?

    private static var firstID: UInt32?
    private static var secondID: UInt32?
    private static var slowID: UInt32?
    private static var sawProgress = false
    private static var sawSlowProgress = false

    private static var downloadsDirectory: URL {
        controller?.debugDownloadsDirectory
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    static func scheduleIfRequested() {
        guard let delay = ProcessInfo.processInfo.environment["SCOPE_DOWNLOAD_TEST"]
            .flatMap(Double.init) else { return }
        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { start() }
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
        poller?.invalidate()
        poller = nil
        heartbeat?.stop()
        print("")
        print("結果：\(failures == 0 ? "PASS" : "FAIL（\(failures) 條）")")
        if ProcessInfo.processInfo.environment["SCOPE_DOWNLOAD_QUIT"] != nil {
            NSApp.terminate(nil)
        }
    }

    // MARK: - 流程

    private static func start() {
        guard let baseString = ProcessInfo.processInfo.environment["SCOPE_DOWNLOAD_BASE"],
              let url = URL(string: baseString) else {
            // 一定要經 `check`：直接 print「FAIL」不會加 `failures`，最後會印出 PASS。
            check(false, "有 SCOPE_DOWNLOAD_BASE（本機測試伺服器的位址）")
            return finish()
        }
        base = url
        expectedSize = ProcessInfo.processInfo.environment["SCOPE_DOWNLOAD_SIZE"]
            .flatMap(Int64.init) ?? 0
        if let threshold = ProcessInfo.processInfo.environment["SCOPE_DOWNLOAD_CANCEL_AT"]
            .flatMap(Int64.init) {
            slowCancelAfter = threshold
        }

        guard let controller = NSApp.windows
            .compactMap({ $0.windowController as? BrowserWindowController })
            .first else {
            check(false, "找得到主視窗")
            return finish()
        }
        self.controller = controller
        self.heartbeat = Heartbeat()

        guard let window = controller.window else {
            check(false, "主視窗存在")
            return finish()
        }
        WindowActivation.ensureKey(window) {
            print("下載診斷：base=\(url.absoluteString) 期望大小=\(expectedSize) 目錄=\(downloadsDirectory.path)")
            // 直接導航到附件網址：Chromium 會建立下載，導航本身不會發生。
            controller.openNewTab(url: url.appending(path: "big.bin"))
            enter(1)
            startPolling()
        }
    }

    private static func enter(_ next: Int) {
        stage = next
        stageStarted = Date()
    }

    private static func elapsed() -> Double { Date().timeIntervalSince(stageStarted) }

    private static func startPolling() {
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poller = timer
    }

    private static func tick() {
        guard let controller else { return }
        let items = controller.debugDownloads

        switch stage {
        case 1:
            guard let item = items.first else {
                if elapsed() > 20 {
                    check(false, "第一個下載出現在清單（等了 20 秒仍未見）")
                    return finish()
                }
                return
            }
            firstID = item.id
            check(true, "第一個下載出現在清單（\(item.filename)）")
            check(controller.debugDownloadsPanelVisible, "下載面板自動出現")
            check(item.filename == "big.bin", "檔名是伺服器給的 big.bin（現在是 \(item.filename)）")
            enter(2)

        case 2:
            guard let id = firstID, let item = items.first(where: { $0.id == id }) else { return }
            if item.receivedBytes > 0 { sawProgress = true }
            if item.phase.isTerminal {
                check(sawProgress, "下載期間收到過 bytes（進度會動）")
                check(item.phase == .completed, "下載完成（現在是 \(item.phase.rawValue)）")
                checkFile(named: "big.bin", expectSize: expectedSize, label: "第一個檔案")
                check(!FileManager.default.fileExists(atPath: item.destination + ".crdownload"),
                      "完成後沒有 .crdownload 殘留")
                guard let base else { return finish() }
                controller.openNewTab(url: base.appending(path: "big.bin"))
                enter(3)
            } else if elapsed() > 60 {
                check(false, "第一個下載在 60 秒內完成（現在收到 \(item.receivedBytes) bytes）")
                return finish()
            }

        case 3:
            guard items.count >= 2 else {
                if elapsed() > 20 {
                    check(false, "第二個下載出現在清單（等了 20 秒仍未見）")
                    return finish()
                }
                return
            }
            let second = items[0]
            secondID = second.id
            check(second.id != firstID, "第二個下載是獨立項目（id 不同）")
            check(second.filename == "big (1).bin",
                  "同名第二次拿到「big (1).bin」（現在是 \(second.filename)）")
            enter(4)

        case 4:
            guard let id = secondID, let item = items.first(where: { $0.id == id }) else { return }
            if item.phase.isTerminal {
                check(item.phase == .completed, "第二個下載完成")
                checkFile(named: "big.bin", expectSize: expectedSize, label: "第一個檔案仍然在")
                checkFile(named: "big (1).bin", expectSize: expectedSize, label: "第二個檔案")
                guard let base else { return finish() }
                // 用慢速下載驗「取消」與「UI 不卡」：快的那個來不及取消。
                heartbeat?.start()
                controller.openNewTab(url: base.appending(path: "slow.bin"))
                enter(5)
            } else if elapsed() > 60 {
                check(false, "第二個下載在 60 秒內完成")
                return finish()
            }

        case 5:
            guard let item = items.first(where: { $0.filename == "slow.bin" }) else {
                if elapsed() > 20 {
                    check(false, "慢速下載出現在清單")
                    return finish()
                }
                return
            }
            slowID = item.id
            check(true, "慢速下載出現在清單（slow.bin）")
            enter(6)

        case 6:
            guard let id = slowID, let item = items.first(where: { $0.id == id }) else { return }
            if item.receivedBytes > 0 { sawSlowProgress = true }
            // 收到足夠資料才取消，否則證明不到「已寫入的半個檔案會被清掉」。
            if (sawSlowProgress && item.receivedBytes >= slowCancelAfter) || elapsed() > 6 {
                note("取消前已收到 \(item.receivedBytes) bytes（\(item.detailText)）")
                // 取消之前先印目錄，證明當時真的有檔案可刪。
                let before = (try? FileManager.default.contentsOfDirectory(
                    atPath: downloadsDirectory.path)) ?? []
                note("取消前目錄：\(before.sorted().joined(separator: ", "))")
                check(sawSlowProgress, "慢速下載真的開始收資料（取消前有東西可刪）")
                controller.debugCancelDownload(id: id)
                enter(7)
            }

        case 7:
            guard let id = slowID, let item = items.first(where: { $0.id == id }) else { return }
            if item.phase == .cancelled {
                check(true, "取消之後狀態是「已取消」")
                check(!FileManager.default.fileExists(atPath: item.destination),
                      "取消之後沒有留下半個檔案（\(item.filename)）")
                check(!FileManager.default.fileExists(atPath: item.destination + ".crdownload"),
                      "取消之後沒有 .crdownload 殘骸")
                checkPlatformTimerWhileDownloading()
                return finish()
            }
            if elapsed() > 20 {
                check(false, "取消在 20 秒內生效（現在是 \(item.phase.rawValue)）")
                return finish()
            }

        default:
            break
        }
    }

    // MARK: - 檔案層面

    private static func checkFile(named name: String, expectSize: Int64, label: String) {
        let url = downloadsDirectory.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            check(false, "\(label)存在於下載目錄（\(name)）")
            return
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int64) ?? -1
        // 其他檔案也要數，才發現得到殘骸。
        let all = (try? FileManager.default.contentsOfDirectory(atPath: downloadsDirectory.path)) ?? []
        note("目錄內容：\(all.sorted().joined(separator: ", "))")
        if expectSize > 0 {
            check(size == expectSize, "\(label)大小 == Content-Length（\(size) vs \(expectSize)）")
        } else {
            check(size > 0, "\(label)大小 > 0（\(size)）")
        }
    }

    // MARK: - 主執行緒有沒有卡住

    /// 進度回呼在主執行緒，同步 I/O 會令它停頓；用 50ms timer 的最大間隔來量。
    /// 同時要斷言心跳次數：timer 沒有跑時 `maxGap` 是 0，會假性通過。
    private static func checkPlatformTimerWhileDownloading() {
        guard let heartbeat else { return }
        heartbeat.stop()
        note("主執行緒心跳：\(heartbeat.ticks) 次，最大間隔 \(String(format: "%.0f", heartbeat.maxGap * 1000))ms")
        check(heartbeat.ticks >= 20, "心跳 timer 真的跑了（\(heartbeat.ticks) 次 ≥ 20）")
        check(heartbeat.maxGap < 0.5,
              "下載期間主執行緒最大停頓 < 500ms（\(String(format: "%.0f", heartbeat.maxGap * 1000))ms）")
    }
}

@MainActor
final class Heartbeat {

    private var timer: Timer?
    private var last = Date()
    private(set) var maxGap: Double = 0
    private(set) var ticks = 0

    func start(interval: Double = 0.05) {
        stop()
        last = Date()
        maxGap = 0
        ticks = 0
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                self.maxGap = max(self.maxGap, now.timeIntervalSince(self.last))
                self.last = now
                self.ticks += 1
            }
        }
        // `.common`：拖視窗、開選單時 timer 仍然要跑，否則會誤判成 UI 卡住。
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}
