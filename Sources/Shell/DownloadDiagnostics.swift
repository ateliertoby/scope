import AppKit
import Browser
import CEFContent
import Foundation

/// C3 的驗收台：下載。
///
/// 為甚麼一定要真 app + 真 HTTP：這一節全部都是**檔案層面**的事實 ——
/// 大小對不對、同名有沒有加後綴、取消之後有沒有留下 `.crdownload`。
/// 假 surface 可以假裝「進度到了」，但假不出「Chromium 真的把 5MB 寫進磁碟」。
///
/// 用法（`scripts/download-test.sh` 會把環境變數都準備好）：
/// ```
/// SCOPE_DOWNLOAD_BASE=http://127.0.0.1:PORT \
/// SCOPE_DOWNLOAD_SIZE=5242880 \
/// SCOPE_DOWNLOADS_DIR=/tmp/.../downloads \
/// SCOPE_DOWNLOAD_TEST=3 ./build/Scope.app/Contents/MacOS/Scope
/// ```
/// 數字 = 引擎啟動後等幾秒才開始。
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
            // 一定要經 `check`：直接 print「FAIL」不會加 `failures`，
            // 於是「甚麼都沒跑到」會印出「結果：PASS」。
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
            // 先開第一個下載。**直接導航到檔案網址**是最接近「使用者按了一條
            // 下載連結」的路徑：Chromium 收到 `Content-Disposition: attachment`
            // （或非可渲染的 MIME）就會建立下載，導航本身不會發生。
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
                // 第二個：同一條網址，應該拿到 (1)。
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
                // 慢速下載：用來驗「取消」與「下載期間 UI 不卡」。
                // 快的那個 0.2 秒就跑完，根本沒有機會取消。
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
            // 收到足夠的資料才取消：太早取消會得到「0 bytes 的取消」，
            // 那樣就證明不到「已寫入的半個檔案會被清掉」。
            if (sawSlowProgress && item.receivedBytes >= slowCancelAfter) || elapsed() > 6 {
                note("取消前已收到 \(item.receivedBytes) bytes（\(item.detailText)）")
                // 取消**之前**先把目錄印出來：這一行是「有沒有東西可刪」的證據。
                // 沒有它，後面「取消後沒有殘骸」那兩條就分不清是我們清了、
                // 還是 Chromium 自己清了（控制組實驗實測：兩種都會發生）。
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
        // 目錄裡的其他檔案也要數：殘骸就是這樣被發現的。
        let all = (try? FileManager.default.contentsOfDirectory(atPath: downloadsDirectory.path)) ?? []
        note("目錄內容：\(all.sorted().joined(separator: ", "))")
        if expectSize > 0 {
            check(size == expectSize, "\(label)大小 == Content-Length（\(size) vs \(expectSize)）")
        } else {
            check(size > 0, "\(label)大小 > 0（\(size)）")
        }
    }

    // MARK: - 主執行緒有沒有卡住

    /// CEF 的下載不是在主執行緒做，但**進度回呼在**。若我們在回呼裡做
    /// 同步 I/O（例如每次都去 stat 檔案），主執行緒會一下一下地停頓。
    ///
    /// 量法：一個 50ms 的 timer，記錄「兩次觸發之間最長的間隔」。
    /// 指標本身也要有對照 —— 若 timer 根本沒有跑（例如 run loop 被
    /// 別的 mode 佔住），`maxGap` 會是 0 而看起來完美，所以同時要斷言
    /// 心跳次數夠多。這是「回傳 true 但乜都冇發生」那一類失敗。
    private static func checkPlatformTimerWhileDownloading() {
        guard let heartbeat else { return }
        heartbeat.stop()
        note("主執行緒心跳：\(heartbeat.ticks) 次，最大間隔 \(String(format: "%.0f", heartbeat.maxGap * 1000))ms")
        check(heartbeat.ticks >= 20, "心跳 timer 真的跑了（\(heartbeat.ticks) 次 ≥ 20）")
        check(heartbeat.maxGap < 0.5,
              "下載期間主執行緒最大停頓 < 500ms（\(String(format: "%.0f", heartbeat.maxGap * 1000))ms）")
    }
}

/// 主執行緒心跳。量「UI 會不會卡」的最小工具。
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
        // `.common` 而不是預設 mode：拖視窗、開選單時 timer 仍然要跑，
        // 否則「UI 卡住」會被誤判成「timer 在 tracing mode 不跑」。
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}
