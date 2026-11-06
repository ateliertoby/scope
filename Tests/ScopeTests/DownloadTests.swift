import Foundation
import Testing

import Content
@testable import Browser

// MARK: - 命名

@Suite("下載命名")
struct DownloadNamingTests {

    @Test("一般檔名不動")
    func plainNameUnchanged() {
        #expect(DownloadNaming.uniqueName(suggested: "report.pdf", exists: { _ in false }) == "report.pdf")
    }

    @Test("同名 → 加 (1)，再同名 → (2)")
    func addsCounter() {
        var taken: Set<String> = ["report.pdf"]
        #expect(DownloadNaming.uniqueName(suggested: "report.pdf", exists: { taken.contains($0) })
                == "report (1).pdf")
        taken.insert("report (1).pdf")
        #expect(DownloadNaming.uniqueName(suggested: "report.pdf", exists: { taken.contains($0) })
                == "report (2).pdf")
    }

    @Test("只取最後一個副檔名：archive.tar.gz → archive.tar (1).gz")
    func onlyLastExtension() {
        let taken: Set<String> = ["archive.tar.gz"]
        #expect(DownloadNaming.uniqueName(suggested: "archive.tar.gz", exists: { taken.contains($0) })
                == "archive.tar (1).gz")
    }

    @Test("隱藏檔沒有副檔名可拆：.gitignore → .gitignore (1)")
    func hiddenFile() {
        let taken: Set<String> = [".gitignore"]
        #expect(DownloadNaming.uniqueName(suggested: ".gitignore", exists: { taken.contains($0) })
                == ".gitignore (1)")
    }

    @Test("沒有副檔名：README → README (1)")
    func noExtension() {
        let taken: Set<String> = ["README"]
        #expect(DownloadNaming.uniqueName(suggested: "README", exists: { taken.contains($0) })
                == "README (1)")
    }

    /// 一萬個都撞名時要回一個仍然可用的名字，而不是 crash 或空字串。
    /// 這一條順便證明上面的副檔名推導不是靠「一定會找到空位」的巧合。
    @Test("所有名字都被佔用時，回一個帶隨機後綴的名字（不會回空字串）")
    func exhaustedFallsBack() {
        let name = DownloadNaming.uniqueName(suggested: "report.pdf", exists: { _ in true })
        #expect(name.hasPrefix("report ("))
        #expect(name.hasSuffix(").pdf"))
        #expect(name != "report.pdf")
    }

    /// 這三條不是潔癖：伺服器給的名字會直接變成磁碟上的路徑。
    /// 一個帶 `/` 或 `..` 的名字可以令檔案寫到別的目錄去。
    @Test("消毒：路徑分隔符變成底線")
    func sanitizeSeparators() {
        #expect(DownloadNaming.sanitize("a/b/c.zip") == "a_b_c.zip")
        #expect(DownloadNaming.sanitize("a:b.zip") == "a_b.zip")
    }

    @Test("消毒：空字串、`.`、`..` 都有 fallback")
    func sanitizeDegenerate() {
        #expect(DownloadNaming.sanitize("") == "download")
        #expect(DownloadNaming.sanitize(".") == "download")
        #expect(DownloadNaming.sanitize("..") == "download")
        #expect(DownloadNaming.sanitize("   ") == "download")
    }
}

// MARK: - 狀態語義

@Suite("下載狀態")
struct DownloadStateTests {

    private func item(received: Int64 = 0, total: Int64 = 100, speed: Int64 = 10,
                      phase: DownloadPhase = .inProgress) -> Download {
        Download(id: 1, tabID: UUID(), filename: "f.bin", destination: "/tmp/f.bin",
                 receivedBytes: received, totalBytes: total, speed: speed, phase: phase)
    }

    @Test("總大小未知時，進度是 nil 而不是 0")
    func unknownTotalHasNoFraction() {
        #expect(item(total: -1).fraction == nil)
        #expect(item(total: 0).fraction == nil)
    }

    @Test("進度會夾在 0…1（伺服器送多了也不畫成 130%）")
    func fractionClamped() {
        #expect(item(received: 50, total: 100).fraction == 0.5)
        #expect(item(received: 130, total: 100).fraction == 1.0)
        // 負數不可能由 CEF 正常產生。當「未知」處理（nil）而不是 0：
        // 畫成 0% 會令人以為「已開始但沒有進展」，而真相是數字壞了。
        #expect(item(received: -5, total: 100).fraction == nil)
    }

    @Test("速度接近 0 時不顯示剩餘時間（除出來的數字是假的）")
    func noRemainingTimeWhenSlow() {
        #expect(item(received: 50, total: 100, speed: 0).remainingSeconds == nil)
        #expect(item(received: 50, total: 100, speed: 500).remainingSeconds == nil)
        // 用真實量級：門檻是 1 KB/s，太小的數字永遠觸發不了。
        #expect(item(received: 1_000_000, total: 5_000_000, speed: 2_000_000)
                    .remainingSeconds == 2)
    }

    @Test("總大小未知時，副標題仍然要說得出「收了多少」")
    func unknownTotalStillShowsReceived() {
        let text = item(received: 2_048, total: -1, speed: -1).detailText
        #expect(text.contains("2.0 KB"))
        #expect(!text.contains("／"))
        #expect(!text.isEmpty)
    }

    @Test("已完成顯示總大小；已取消顯示「已取消」")
    func terminalTexts() {
        #expect(item(received: 100, total: 100, phase: .completed).detailText == "100 B")
        #expect(item(phase: .cancelled).detailText == "已取消")
        #expect(item(phase: .cancelling).detailText == "正在取消…")
    }

    /// 三個 bool 的組合沒有文件保證，所以把優先次序釘住。
    /// 實測（CEF 156）最後一次更新是 `active=0 complete=1`，但這一條驗的是
    /// 「即使引擎同時說 active 與 complete，結果仍然是完成」——
    /// 錯的話症狀是「完成的項目停在 93%」，沒有錯誤訊息。
    @Test("phaseHint 的優先次序：canceled > complete > active")
    func phaseHintOrder() {
        let completed = DownloadUpdate(id: 1, currentPath: "", receivedBytes: 1, totalBytes: 1,
                                      speed: 0, isActive: true, isComplete: true, isCanceled: false)
        #expect(completed.phaseHint == .completed)

        let canceled = DownloadUpdate(id: 1, currentPath: "", receivedBytes: 1, totalBytes: 1,
                                     speed: 0, isActive: true, isComplete: true, isCanceled: true)
        #expect(canceled.phaseHint == .cancelled)

        let idle = DownloadUpdate(id: 1, currentPath: "", receivedBytes: 1, totalBytes: 1,
                                 speed: 0, isActive: false, isComplete: false, isCanceled: false)
        #expect(idle.phaseHint == .failed)
    }

    @Test("正在取消時，引擎再報 inProgress 也不會閃回「下載中」")
    func cancellingIsSticky() {
        #expect(TabStore.phase(for: .inProgress, current: .cancelling) == .cancelling)
        #expect(TabStore.phase(for: .inProgress, current: .inProgress) == .inProgress)
        #expect(TabStore.phase(for: .inProgress, current: nil) == .inProgress)
        #expect(TabStore.phase(for: .cancelled, current: .cancelling) == .cancelled)
    }
}

// MARK: - 清單

@Suite("下載清單")
@MainActor
struct DownloadCenterTests {

    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "scope-download-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("最新的在最前面")
    func newestFirst() throws {
        let center = DownloadCenter(directory: try tempDirectory())
        center.ensureDirectory()
        _ = center.begin(id: 1, tabID: UUID(), suggestedName: "a.bin")
        _ = center.begin(id: 2, tabID: UUID(), suggestedName: "b.bin")
        #expect(center.items.map(\.id) == [2, 1])
    }

    @Test("同名第二次會拿到 (1)，而且第一個項目沒有被改動")
    func secondDownloadGetsSuffix() throws {
        let center = DownloadCenter(directory: try tempDirectory())
        center.ensureDirectory()
        let first = center.begin(id: 1, tabID: UUID(), suggestedName: "file.bin")
        // 模擬第一個檔案已經寫出來了 —— 真實情況是 Chromium 在完成時 rename。
        FileManager.default.createFile(atPath: first.destination, contents: Data("x".utf8))

        let second = center.begin(id: 2, tabID: UUID(), suggestedName: "file.bin")
        #expect(first.filename == "file.bin")
        #expect(second.filename == "file (1).bin")
        #expect(second.destination != first.destination)
    }

    @Test("未知 id 的更新回 false，不會憑空生出項目")
    func updateUnknownID() throws {
        let center = DownloadCenter(directory: try tempDirectory())
        #expect(center.update(id: 99, receivedBytes: 1, totalBytes: 2, speed: 3, phase: .inProgress) == false)
        #expect(center.items.isEmpty)
    }

    @Test("進入終態之後不再接受更新（完成後又被改回「下載中」是實測到的行為）")
    func terminalIsFinal() throws {
        let center = DownloadCenter(directory: try tempDirectory())
        center.ensureDirectory()
        _ = center.begin(id: 1, tabID: UUID(), suggestedName: "a.bin")
        #expect(center.update(id: 1, receivedBytes: 10, totalBytes: 10, speed: 0, phase: .completed))
        #expect(center.update(id: 1, receivedBytes: 9, totalBytes: 10, speed: 5, phase: .inProgress) == false)
        #expect(center.items[0].phase == .completed)
        #expect(center.items[0].receivedBytes == 10)
    }

    @Test("重新載入同一個值不算變動（5MB 會送上千次更新）")
    func unchangedUpdateIsIgnored() throws {
        let center = DownloadCenter(directory: try tempDirectory())
        center.ensureDirectory()
        _ = center.begin(id: 1, tabID: UUID(), suggestedName: "a.bin")
        #expect(center.update(id: 1, receivedBytes: 5, totalBytes: 10, speed: 1, phase: .inProgress))
        #expect(center.update(id: 1, receivedBytes: 5, totalBytes: 10, speed: 1, phase: .inProgress) == false)
    }

    @Test("清除已結束只清終態的項目")
    func clearFinished() throws {
        let center = DownloadCenter(directory: try tempDirectory())
        center.ensureDirectory()
        _ = center.begin(id: 1, tabID: UUID(), suggestedName: "a.bin")
        _ = center.begin(id: 2, tabID: UUID(), suggestedName: "b.bin")
        _ = center.update(id: 1, receivedBytes: 10, totalBytes: 10, speed: 0, phase: .completed)
        center.clearFinished()
        #expect(center.items.map(\.id) == [2])
    }
}

// MARK: - 路由（surface → store → 清單）

@Suite("下載路由")
@MainActor
struct DownloadRoutingTests {

    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "scope-download-route-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore() throws -> (TabStore, FakeSurface, URL) {
        let directory = try tempDirectory()
        let store = TabStore(makeSurface: { FakeSurface(frame: .zero) }, downloadsDirectory: directory)
        store.newTab(url: URL(string: "https://example.test/")!)
        return (store, store.tabs[0].surface as! FakeSurface, directory)
    }

    @Test("引擎問路徑 → 建項目、回一個在下載目錄裡的路徑")
    func destinationCreatesItem() throws {
        let (store, surface, directory) = try makeStore()
        let start = DownloadStart(id: 7, suggestedName: "big.bin",
                                  url: URL(string: "https://example.test/big.bin")!)
        let destination = store.surface(surface, destinationFor: start)

        #expect(destination != nil)
        #expect(destination?.path.hasPrefix(directory.path) == true)
        #expect(destination?.lastPathComponent == "big.bin")
        #expect(store.downloads.items.count == 1)
        #expect(store.downloads.items[0].tabID == store.tabs[0].id)
        #expect(store.downloads.items[0].phase == .inProgress)
    }

    @Test("沒有對應分頁的 surface → 回 nil（不寫檔）")
    func unknownSurfaceIsRefused() throws {
        let (store, _, _) = try makeStore()
        let orphan = FakeSurface(frame: .zero)
        let start = DownloadStart(id: 8, suggestedName: "x.bin",
                                  url: URL(string: "https://example.test/x.bin")!)
        #expect(store.surface(orphan, destinationFor: start) == nil)
        #expect(store.downloads.items.isEmpty)
    }

    @Test("進度更新 → 完成，而且清單反映出來")
    func progressToCompletion() throws {
        let (store, surface, directory) = try makeStore()
        let start = DownloadStart(id: 9, suggestedName: "f.bin",
                                  url: URL(string: "https://example.test/f.bin")!)
        _ = store.surface(surface, destinationFor: start)

        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 9, currentPath: directory.appending(path: "f.bin.crdownload").path,
            receivedBytes: 50, totalBytes: 100, speed: 25,
            isActive: true, isComplete: false, isCanceled: false))
        #expect(store.downloads.items[0].receivedBytes == 50)
        #expect(store.downloads.items[0].phase == .inProgress)

        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 9, currentPath: directory.appending(path: "f.bin").path,
            receivedBytes: 100, totalBytes: 100, speed: 0,
            isActive: true, isComplete: true, isCanceled: false))
        #expect(store.downloads.items[0].phase == .completed)
        // 完成之後不應該再留著 surface（否則關掉的 tab 會被下載清單鎖住）。
        // 之後再送一次更新不應該改變任何東西 —— 這一條同時證明
        // 「終態是最終的」，而 `update` 早退不會令狀態回捲。
        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 9, currentPath: "", receivedBytes: 100, totalBytes: 100, speed: 0,
            isActive: true, isComplete: true, isCanceled: false))
        #expect(store.downloads.items[0].phase == .completed)
    }

    @Test("取消 → 叫 surface 取消，並進入「正在取消」")
    func cancelAsksEngine() throws {
        let (store, surface, directory) = try makeStore()
        let start = DownloadStart(id: 11, suggestedName: "slow.bin",
                                  url: URL(string: "https://example.test/slow.bin")!)
        _ = store.surface(surface, destinationFor: start)
        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 11, currentPath: directory.appending(path: "slow.bin.crdownload").path,
            receivedBytes: 10, totalBytes: 1_000, speed: 1,
            isActive: true, isComplete: false, isCanceled: false))

        store.cancelDownload(id: 11)
        #expect(surface.cancelledDownloadIDs == [11])
        #expect(store.downloads.items[0].phase == .cancelling)

        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 11, currentPath: "", receivedBytes: 10, totalBytes: 1_000, speed: 0,
            isActive: false, isComplete: false, isCanceled: true))
        #expect(store.downloads.items[0].phase == .cancelled)
    }

    /// 這一條是「取消要真的刪檔」的單元版：只證明**檔案層面**的清理，
    /// 真 CEF 的行為由 `SCOPE_DOWNLOAD_TEST` 驗（它會看實際的 `.crdownload`）。
    @Test("取消之後，半個檔案與 .crdownload 都不見了")
    func cancelRemovesResidue() throws {
        let (store, surface, directory) = try makeStore()
        let start = DownloadStart(id: 12, suggestedName: "half.bin",
                                  url: URL(string: "https://example.test/half.bin")!)
        let destination = try #require(store.surface(surface, destinationFor: start))
        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 12, currentPath: destination.path + ".crdownload",
            receivedBytes: 10, totalBytes: 1_000, speed: 1,
            isActive: true, isComplete: false, isCanceled: false))

        // 模擬 Chromium 正在寫的那個檔案。
        try Data("partial".utf8).write(to: URL(fileURLWithPath: destination.path + ".crdownload"))
        #expect(FileManager.default.fileExists(atPath: destination.path + ".crdownload"))

        store.cancelDownload(id: 12)
        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 12, currentPath: destination.path + ".crdownload",
            receivedBytes: 10, totalBytes: 1_000, speed: 0,
            isActive: false, isComplete: false, isCanceled: true))

        #expect(!FileManager.default.fileExists(atPath: destination.path + ".crdownload"))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        // 目錄本身要留下來（我們建立的是使用者的下載目錄，不是暫存檔）。
        #expect(FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("下載失敗也清殘骸")
    func failedRemovesResidue() throws {
        let (store, surface, _) = try makeStore()
        let start = DownloadStart(id: 13, suggestedName: "bad.bin",
                                  url: URL(string: "https://example.test/bad.bin")!)
        let destination = try #require(store.surface(surface, destinationFor: start))
        try Data("x".utf8).write(to: URL(fileURLWithPath: destination.path))
        _ = store.surface(surface, didUpdate: DownloadUpdate(
            id: 13, currentPath: destination.path, receivedBytes: 1, totalBytes: 10, speed: 0,
            isActive: false, isComplete: false, isCanceled: false))
        #expect(store.downloads.items[0].phase == .failed)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
}
