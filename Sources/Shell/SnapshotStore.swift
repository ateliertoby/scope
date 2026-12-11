import AppKit
import Foundation

/// 休眠分頁的畫面快照：寫／讀／刪 PNG。
/// **它是 cache，不是真相**：失敗一律回 `nil`／`false`，不拋錯、不中止休眠。
@MainActor
public final class SnapshotStore {

    public struct Record: Equatable, Sendable {
        public let name: String
        public let bytes: Int
        public let width: Int
        public let height: Int
        /// 縮過幾次（0 = 原尺寸），每次寬度減半。
        public let downscales: Int

        public var downscaled: Bool { downscales > 0 }
    }

    /// 單張上限。超過就縮小，不是不寫。
    public static let defaultMaxBytes = 3 * 1024 * 1024
    /// 像素寬上限。
    public static let defaultMaxWidth = 2400
    /// 最多留幾個檔（由最舊開始刪）。
    public nonisolated static let defaultMaxFiles = 40
    public nonisolated static let defaultMaxAge: TimeInterval = 7 * 24 * 60 * 60
    /// 整個目錄的硬上限；只有 `maxFiles` 不夠。
    public nonisolated static let defaultMaxTotalBytes = 60 * 1024 * 1024

    public let directory: URL
    public let maxBytes: Int
    public let maxWidth: Int
    public let maxFiles: Int
    public let maxAge: TimeInterval
    public let maxTotalBytes: Int

    /// 診斷用：失敗時只回 nil，所以要有計數。
    public private(set) var writeFailures = 0
    public private(set) var readFailures = 0

    /// 與 `session.db` 同一個資料夾。`SCOPE_HIB_DIR` 可以蓋掉。
    public static func defaultDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["SCOPE_HIB_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appending(path: "Scope/Default/snapshots")
    }

    public init(directory: URL,
                maxBytes: Int = SnapshotStore.defaultMaxBytes,
                maxWidth: Int = SnapshotStore.defaultMaxWidth,
                maxFiles: Int = SnapshotStore.defaultMaxFiles,
                maxAge: TimeInterval = SnapshotStore.defaultMaxAge,
                maxTotalBytes: Int = SnapshotStore.defaultMaxTotalBytes) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxWidth = maxWidth
        self.maxFiles = maxFiles
        self.maxAge = maxAge
        self.maxTotalBytes = maxTotalBytes
    }

    // MARK: - 寫

    /// `Sendable`：由背景執行緒交回主執行緒。
    public struct Encoded: Sendable, Equatable {
        public let data: Data
        public let width: Int
        public let height: Int
        public let downscales: Int
    }

    /// 把圖變成符合預算的 PNG。**`nonisolated`**：要在背景佇列跑。
    /// 先夾寬度，再逐級縮小；PNG 的大小取決於內容，不能用公式猜倍率。
    public nonisolated static func encodePNG(_ image: CGImage,
                                             maxBytes: Int,
                                             maxWidth: Int) -> Encoded? {
        var working = image
        var downscales = 0

        if working.width > maxWidth, let resized = resized(working, toWidth: maxWidth) {
            working = resized
            downscales += 1
        }

        guard var data = pngData(working) else { return nil }

        while data.count > maxBytes, working.width > 400,
              let resized = resized(working, toWidth: working.width / 2) {
            working = resized
            downscales += 1
            guard let again = pngData(working) else { return nil }
            data = again
        }

        return Encoded(data: data, width: working.width,
                       height: working.height, downscales: downscales)
    }

    /// 先寫 `.tmp` 再改名，寫到一半中斷不會留下讀不出來的檔案。
    public nonisolated static func writeEncoded(_ data: Data,
                                                directory: URL,
                                                name: String) -> Bool {
        let url = directory.appending(path: name)
        let temp = directory.appending(path: name + ".tmp")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temp, options: .atomic)
            // `moveItem` 不會覆寫已存在的目標。
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            try FileManager.default.moveItem(at: temp, to: url)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            NSLog("[scope] snapshot：寫入失敗（%@）", error.localizedDescription)
            return false
        }
    }

    /// `nil` = 這次沒有 snapshot，呼叫者必須照樣休眠。
    @discardableResult
    public func write(_ image: CGImage, tabID: UUID, now: Date = Date()) -> Record? {
        guard let encoded = Self.encodePNG(image, maxBytes: maxBytes, maxWidth: maxWidth) else {
            writeFailures += 1
            NSLog("[scope] snapshot：PNG 編碼失敗（%dx%d）", image.width, image.height)
            return nil
        }

        let name = Self.name(tabID: tabID, now: now)
        guard Self.writeEncoded(encoded.data, directory: directory, name: name) else {
            writeFailures += 1
            return nil
        }

        prune(now: now)

        return Record(name: name, bytes: encoded.data.count,
                      width: encoded.width, height: encoded.height,
                      downscales: encoded.downscales)
    }

    // MARK: - 讀

    /// **缺失、截斷、不是 PNG 一律回 nil**。解碼之前先檢查 `IEND`：`NSBitmapImageRep` 會解出截斷 PNG 的上半截。
    public func read(named name: String) -> CGImage? {
        let url = directory.appending(path: name)
        guard let data = try? Data(contentsOf: url) else {
            readFailures += 1
            return nil
        }
        guard Self.looksLikeCompletePNG(data) else {
            readFailures += 1
            NSLog("[scope] snapshot：檔案不完整（%@，%d bytes）", name, data.count)
            return nil
        }
        guard let rep = NSBitmapImageRep(data: data), let image = rep.cgImage else {
            readFailures += 1
            NSLog("[scope] snapshot：解碼失敗（%@）", name)
            return nil
        }
        return image
    }

    public func exists(named name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: name).path)
    }

    // MARK: - 刪

    @discardableResult
    public func delete(named name: String) -> Bool {
        Self.delete(named: name, in: directory)
    }

    private nonisolated static func delete(named name: String, in directory: URL) -> Bool {
        let url = directory.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            NSLog("[scope] snapshot：刪除失敗（%@）", error.localizedDescription)
            return false
        }
    }

    /// 分頁關閉時刪掉它所有快照。用**完整** UUID 做前綴，避免誤刪別的分頁。
    @discardableResult
    public func deleteAll(for tabID: UUID) -> Int {
        let prefix = tabID.uuidString + "-"
        var removed = 0
        for name in fileNames() where name.hasPrefix(prefix) {
            if delete(named: name) { removed += 1 }
        }
        return removed
    }

    // MARK: - 清理

    /// 按檔案數、年齡、總大小清理，回傳刪了幾個。
    /// **年齡看檔名裡的 timestamp**（修改時間會被複製或備份改掉），解析不到才退回修改時間。
    /// **最新那一個不會只因為太大而被刪**，否則剛寫完就會刪掉自己。
    @discardableResult
    public func prune(now: Date = Date()) -> Int {
        Self.prune(directory: directory, maxFiles: maxFiles, maxAge: maxAge,
                   maxTotalBytes: maxTotalBytes, now: now)
    }

    /// 同一份規則的 **`nonisolated`** 版本：休眠在背景佇列寫完之後直接呼叫。
    @discardableResult
    public nonisolated static func prune(directory: URL,
                                         maxFiles: Int = SnapshotStore.defaultMaxFiles,
                                         maxAge: TimeInterval = SnapshotStore.defaultMaxAge,
                                         maxTotalBytes: Int = SnapshotStore.defaultMaxTotalBytes,
                                         now: Date = Date()) -> Int {
        let entries = fileEntries(in: directory)
        guard !entries.isEmpty else { return 0 }

        let sorted = entries.sorted { $0.created > $1.created }
        var removed = 0
        var keptBytes = 0

        for (index, entry) in sorted.enumerated() {
            let tooMany = index >= maxFiles
            let tooOld = now.timeIntervalSince(entry.created) > maxAge
            let tooBig = keptBytes + entry.bytes > maxTotalBytes && index > 0
            if tooMany || tooOld || tooBig {
                if delete(named: entry.name, in: directory) { removed += 1 }
            } else {
                keptBytes += entry.bytes
            }
        }
        return removed
    }

    public var fileCount: Int { fileNames().count }

    public var totalBytes: Int { fileEntries().reduce(0) { $0 + $1.bytes } }

    public func fileNames() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
            .filter { $0.hasSuffix(".png") }
            .sorted() ?? []
    }

    var fileEntriesForTesting: [(name: String, bytes: Int, created: Date)] {
        fileEntries().map { (name: $0.name, bytes: $0.bytes, created: $0.created) }
    }

    /// **只給診斷用**：把整個目錄清掉。
    public func removeAllForDiagnostics() {
        for name in fileNames() { _ = delete(named: name) }
    }

    // MARK: - 內部

    private struct Entry {
        let name: String
        let bytes: Int
        /// 由檔名解析；解析不到時退回檔案修改時間。
        let created: Date
    }

    private func fileEntries() -> [Entry] { Self.fileEntries(in: directory) }

    private nonisolated static func fileEntries(in directory: URL) -> [Entry] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.compactMap { url in
            guard url.pathExtension == "png" else { return nil }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let modified = values?.contentModificationDate ?? .distantPast
            return Entry(name: url.lastPathComponent,
                         bytes: values?.fileSize ?? 0,
                         created: captureDate(fromName: url.lastPathComponent) ?? modified)
        }
    }

    /// `<tab-uuid>-<millis>.png`。用毫秒，避免同一秒內撞名。
    static func name(tabID: UUID, now: Date) -> String {
        let millis = Int((now.timeIntervalSince1970 * 1000).rounded())
        return "\(tabID.uuidString)-\(millis).png"
    }

    /// 解析不到回 nil。
    nonisolated static func captureDate(fromName name: String) -> Date? {
        guard name.hasSuffix(".png") else { return nil }
        let stem = String(name.dropLast(4))
        guard let dash = stem.lastIndex(of: "-") else { return nil }
        let digits = stem[stem.index(after: dash)...]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let millis = Double(digits) else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }

    /// 最後 12 bytes 一定是 IEND chunk。只擋截斷，不驗 CRC。
    static func looksLikeCompletePNG(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let tail = data.suffix(12)
        guard tail.count == 12 else { return false }
        let magic = Array(tail)[4..<8]
        return magic == [0x49, 0x45, 0x4E, 0x44]  // I E N D
    }

    nonisolated static func pngData(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }

    /// 用 sRGB 8-bit RGBA 等比縮放。
    nonisolated static func resized(_ image: CGImage, toWidth width: Int) -> CGImage? {
        guard width > 0, image.width > 0 else { return nil }
        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
