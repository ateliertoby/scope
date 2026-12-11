import AppKit
import Foundation
import Testing

@testable import Shell

/// `SnapshotStore` 的語義。
///
/// 這些測試刻意用**真的 PNG 檔**（寫進暫存目錄、真的讀回來），不 mock 檔案系統：
/// 這裡最容易出錯的地方正是「檔案不存在」「檔案截斷」「目錄是檔案」——
/// 一個 in-memory 的假 store 會把這些全部變成「測試永遠通過」。
@MainActor
struct SnapshotStoreTests {

    // MARK: - 輔助

    private func makeStore(maxBytes: Int = SnapshotStore.defaultMaxBytes,
                           maxWidth: Int = SnapshotStore.defaultMaxWidth,
                           maxFiles: Int = SnapshotStore.defaultMaxFiles,
                           maxAge: TimeInterval = SnapshotStore.defaultMaxAge,
                           maxTotalBytes: Int = SnapshotStore.defaultMaxTotalBytes) -> SnapshotStore {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "scope-snapshot-tests-\(UUID().uuidString)")
        return SnapshotStore(directory: dir, maxBytes: maxBytes, maxWidth: maxWidth,
                             maxFiles: maxFiles, maxAge: maxAge,
                             maxTotalBytes: maxTotalBytes)
    }

    /// 單色圖。
    private func solid(_ width: Int, _ height: Int, _ rgb: (Int, Int, Int)) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: width, height: height,
                            bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: CGFloat(rgb.0) / 255, green: CGFloat(rgb.1) / 255,
                         blue: CGFloat(rgb.2) / 255, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// 可重現的雜訊。用固定的 LCG 而不是 `arc4random`：一個偶爾「剛好壓得很細」
    /// 的測試會在 CI 上紅一次，然後沒有人知道為甚麼。
    private func noise(_ width: Int, _ height: Int, seed: UInt64 = 0x5EED) -> CGImage {
        var state = seed
        func next() -> UInt8 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = next(); bytes[i + 1] = next(); bytes[i + 2] = next()
            bytes[i + 3] = 255
        }
        let ctx = bytes.withUnsafeMutableBytes { raw -> CGContext? in
            CGContext(data: raw.baseAddress, width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }!
        return ctx.makeImage()!
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> (Int, Int, Int) {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        bytes.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let cx = min(max(x, 0), w - 1), cy = min(max(y, 0), h - 1)
        let i = (cy * w + cx) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }

    private func fileCountOnDisk(_ store: SnapshotStore) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path))?.count ?? 0
    }

    // MARK: - 命名

    @Test("檔名以完整 tab UUID 開頭，並以 .png 結尾")
    func nameUsesTabIdentifier() {
        let store = makeStore()
        let tab = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000.123)
        let name = SnapshotStore.name(tabID: tab, now: now)
        #expect(name.hasPrefix(tab.uuidString + "-"))
        #expect(name.hasSuffix(".png"))
        // 毫秒：同一秒內的兩次休眠不可以撞名。
        let later = SnapshotStore.name(tabID: tab, now: now.addingTimeInterval(0.001))
        #expect(name != later)
    }

    @Test("寫入之後讀得回來，而且是同一個顏色")
    func roundTripPreservesPixels() throws {
        let store = makeStore()
        let image = solid(200, 120, (12, 200, 90))
        let record = try #require(store.write(image, tabID: UUID()))
        #expect(record.width == 200 && record.height == 120)
        #expect(record.downscales == 0)
        #expect(store.exists(named: record.name))
        let decoded = try #require(store.read(named: record.name))
        let center = pixel(decoded, x: 100, y: 60)
        #expect(abs(center.0 - 12) <= 2 && abs(center.1 - 200) <= 2 && abs(center.2 - 90) <= 2)
    }

    // MARK: - 上限

    @Test("超過 3MB 會縮細，縮到 ≤ 上限為止")
    func oversizedImageIsDownscaledUnderCap() throws {
        // 800×600 的雜訊 @2x 之後仍然是雜訊 —— PNG 對隨機資料幾乎沒有壓縮率。
        let store = makeStore(maxBytes: 512 * 1024)
        let raw = SnapshotStore.pngData(noise(1200, 900))?.count ?? 0
        #expect(raw > 512 * 1024, "前提：原圖要大於上限（現在 \(raw) bytes）")
        let record = try #require(store.write(noise(1200, 900), tabID: UUID()))
        #expect(record.downscaled)
        #expect(record.bytes <= 512 * 1024)
        #expect(record.width < 1200)
        // 縮完之後仍然是「這張圖」，不是一張白紙。
        let decoded = try #require(store.read(named: record.name))
        #expect(decoded.width == record.width)
    }

    @Test("寬度超過上限會縮到上限（與檔案大小無關）")
    func wideImageIsClampedToMaxWidth() throws {
        let store = makeStore(maxBytes: 10 * 1024 * 1024, maxWidth: 500)
        let record = try #require(store.write(solid(1600, 400, (200, 200, 200)), tabID: UUID()))
        #expect(record.width == 500)
        #expect(record.downscales == 1)
        #expect(record.height == 125)  // 等比
    }

    @Test("目錄建不出來時回 nil，不是 crash（D2：snapshot 是 cache）")
    func writeFailureReturnsNil() {
        // 把「目錄」這個路徑變成一個普通檔案 —— `createDirectory` 必然失敗。
        let path = FileManager.default.temporaryDirectory
            .appending(path: "scope-snapshot-blocked-\(UUID().uuidString)")
        try? Data("not a directory".utf8).write(to: path)
        let store = SnapshotStore(directory: path)
        #expect(store.write(solid(40, 40, (1, 2, 3)), tabID: UUID()) == nil)
        #expect(store.writeFailures == 1)
    }

    // MARK: - 讀壞檔

    @Test("不存在的檔回 nil")
    func missingFileReturnsNil() {
        let store = makeStore()
        #expect(store.read(named: "nope-\(UUID().uuidString).png") == nil)
    }

    @Test("截斷的 PNG 回 nil，不會給半張圖")
    func truncatedPNGReturnsNil() throws {
        let store = makeStore()
        let record = try #require(store.write(solid(300, 200, (10, 10, 10)), tabID: UUID()))
        let url = store.directory.appending(path: record.name)
        let data = try Data(contentsOf: url)
        let truncated = data.prefix(data.count / 2)
        let brokenName = "truncated-\(UUID().uuidString).png"
        try truncated.write(to: store.directory.appending(path: brokenName))

        #expect(SnapshotStore.looksLikeCompletePNG(data))
        #expect(!SnapshotStore.looksLikeCompletePNG(truncated))
        #expect(store.read(named: brokenName) == nil)
    }

    @Test("內容是垃圾但檔名是 .png：回 nil")
    func junkFileReturnsNil() throws {
        let store = makeStore()
        let name = "junk-\(UUID().uuidString).png"
        // 目錄要自己建：這個測試沒有先寫過任何檔，所以目錄未存在。
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("definitely not a png".utf8).write(to: store.directory.appending(path: name))
        #expect(store.read(named: name) == nil)
    }

    // MARK: - 刪

    @Test("deleteAll 只刪這一個分頁的檔，不會誤刪別人的")
    func deleteAllIsScopedToTab() throws {
        let store = makeStore()
        let mine = UUID(), other = UUID()
        let a = try #require(store.write(solid(60, 40, (1, 1, 1)), tabID: mine))
        let b = try #require(store.write(solid(60, 40, (2, 2, 2)), tabID: mine,
                                         now: Date().addingTimeInterval(0.01)))
        let c = try #require(store.write(solid(60, 40, (3, 3, 3)), tabID: other))

        #expect(store.deleteAll(for: mine) == 2)
        #expect(!store.exists(named: a.name))
        #expect(!store.exists(named: b.name))
        #expect(store.exists(named: c.name))
    }

    @Test("刪不存在的檔回 false，不是 crash")
    func deleteMissingReturnsFalse() {
        let store = makeStore()
        #expect(store.delete(named: "missing.png") == false)
    }

    // MARK: - 清理

    @Test("檔案數上限：留下最新的一個")
    func pruneByCountKeepsNewest() throws {
        let store = makeStore(maxFiles: 3)
        let tab = UUID()
        var names: [String] = []
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<6 {
            let record = try #require(store.write(solid(40, 30, (i * 20, 0, 0)), tabID: tab,
                                                  now: base.addingTimeInterval(Double(i))))
            names.append(record.name)
        }
        #expect(store.fileCount == 3)
        // 最新的三個還在。`prune` 是按修改日期排的，而這裡的寫入時間與
        // 修改時間一致（同一個進程、同一個檔案系統）。
        for name in names.suffix(3) {
            #expect(store.exists(named: name), "最新的應該留著：\(name)")
        }
        for name in names.prefix(3) {
            #expect(!store.exists(named: name), "最舊的應該被刪：\(name)")
        }
    }

    @Test("年齡上限：過期的檔在「下一次寫入」時就被清掉（不必等啟動）")
    func pruneByAgeRemovesOldFiles() throws {
        let store = makeStore(maxAge: 60)
        let old = try #require(store.write(solid(40, 30, (5, 5, 5)), tabID: UUID(),
                                           now: Date().addingTimeInterval(-3600)))
        #expect(store.exists(named: old.name), "前提：剛寫完的時候它還在（相對自己並不老）")

        let fresh = try #require(store.write(solid(40, 30, (6, 6, 6)), tabID: UUID()))
        // `write` 內部會呼叫 `prune`：不這樣做的話「40 個上限」要等到下次啟動
        // 才生效，而診斷裡「寫 45 個之後剩 40 個」會變成偶爾紅。
        #expect(!store.exists(named: old.name), "過期的那張應該在這次寫入時被清掉")
        #expect(store.exists(named: fresh.name))
    }

    @Test("總大小上限：即使檔案數未到，也不可以無限增長")
    func pruneByTotalBytes() throws {
        let writer = makeStore(maxFiles: 40, maxAge: .greatestFiniteMagnitude)
        let tab = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var names: [String] = []
        for i in 0..<6 {
            let record = try #require(writer.write(noise(200, 150), tabID: tab,
                                                   now: base.addingTimeInterval(Double(i))))
            names.append(record.name)
        }
        let perFile = try #require(writer.fileEntriesForTesting.first?.bytes)
        // 預算剛好夠兩張多一點 → 應該留下最新的兩張，其餘清掉。
        let tighter = SnapshotStore(directory: writer.directory,
                                    maxBytes: SnapshotStore.defaultMaxBytes,
                                    maxWidth: SnapshotStore.defaultMaxWidth,
                                    maxFiles: 40,
                                    maxAge: .greatestFiniteMagnitude,
                                    maxTotalBytes: perFile * 2 + perFile / 2)
        _ = tighter.prune()
        #expect(tighter.totalBytes <= perFile * 2 + perFile / 2,
                "現在 \(tighter.totalBytes) bytes，每張 \(perFile)")
        #expect(tighter.fileCount == 2, "現在 \(tighter.fileCount) 個")
        // 由最舊開始刪，所以留下的應該是最新的兩個。
        #expect(tighter.exists(named: names[5]))
        #expect(tighter.exists(named: names[4]))
        #expect(!tighter.exists(named: names[0]))
    }

    @Test("單張圖大於總預算時仍然保留最新那一張（否則寫完即被自己刪掉）")
    func newestSurvivesEvenIfBiggerThanTotalBudget() throws {
        let writer = makeStore(maxFiles: 40, maxAge: .greatestFiniteMagnitude)
        let record = try #require(writer.write(noise(200, 150), tabID: UUID()))
        let perFile = try #require(writer.fileEntriesForTesting.first?.bytes)
        let tighter = SnapshotStore(directory: writer.directory,
                                    maxBytes: SnapshotStore.defaultMaxBytes,
                                    maxWidth: SnapshotStore.defaultMaxWidth,
                                    maxFiles: 40,
                                    maxAge: .greatestFiniteMagnitude,
                                    maxTotalBytes: perFile / 2)
        _ = tighter.prune()
        #expect(tighter.exists(named: record.name), "最新那一張一定是使用者最可能還原的那一張")
        #expect(tighter.fileCount == 1)
    }

    @Test("writeEncoded 之後在背景呼叫靜態 prune：三個上限都生效（休眠走的就是這條路）")
    func staticPruneEnforcesLimitsOffInstance() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let data = Data(repeating: 0xAB, count: 1000)

        /// 寫 5 個檔（索引 0 最新，每個相隔 10 秒），離開 main actor 清理，回傳留下的索引。
        func survivors(maxFiles: Int = 100,
                       maxAge: TimeInterval = .greatestFiniteMagnitude,
                       maxTotalBytes: Int = .max) async throws -> [Int] {
            let dir = FileManager.default.temporaryDirectory
                .appending(path: "scope-snapshot-tests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let names = (0..<5).map {
                SnapshotStore.name(tabID: UUID(), now: now.addingTimeInterval(Double($0) * -10))
            }
            let removed = await Task.detached {
                for name in names {
                    #expect(SnapshotStore.writeEncoded(data, directory: dir, name: name))
                }
                return SnapshotStore.prune(directory: dir, maxFiles: maxFiles, maxAge: maxAge,
                                           maxTotalBytes: maxTotalBytes, now: now)
            }.value
            let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
            #expect(removed == names.count - left.count)
            return names.indices.filter { left.contains(names[$0]) }
        }

        #expect(try await survivors() == [0, 1, 2, 3, 4], "前提：沒有超過上限就一個都不刪")
        #expect(try await survivors(maxFiles: 2) == [0, 1])
        #expect(try await survivors(maxAge: 25) == [0, 1, 2])
        #expect(try await survivors(maxTotalBytes: 3500) == [0, 1, 2])
    }

    @Test("檔名裡的時間就是「幾時拍」，不是檔案修改時間")
    func ageUsesFilenameTimestamp() throws {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let record = try #require(store.write(solid(40, 30, (7, 7, 7)), tabID: UUID(), now: base))
        // 把磁碟上的修改時間改成「現在」——若 prune 看修改時間，這個檔就永遠不過期。
        try FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: store.directory.appending(path: record.name).path)
        #expect(SnapshotStore.captureDate(fromName: record.name) == base)
        let removed = store.prune(now: base.addingTimeInterval(SnapshotStore.defaultMaxAge + 60))
        #expect(removed >= 1)
        #expect(!store.exists(named: record.name))
    }

    @Test("寫完之後目錄裡沒有殘留的 .tmp")
    func noTempFilesLeftBehind() throws {
        let store = makeStore()
        _ = store.write(solid(80, 60, (9, 9, 9)), tabID: UUID())
        let all = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        #expect(all.allSatisfy { !$0.hasSuffix(".tmp") })
        #expect(all.contains { $0.hasSuffix(".png") })
        #expect(fileCountOnDisk(store) == store.fileCount)
    }
}
