import AppKit
import Foundation

/// 休眠分頁的畫面快照：寫／讀／刪 PNG。
///
/// **它是 cache，不是真相**（M3 D2）。所以這裡的每一個失敗路徑都回 `nil` 或
/// `false`，不拋錯、不中止休眠 —— 磁碟滿、檔案被防毒軟件移走、PNG 寫到一半
/// 斷電，正確反應都是「照樣休眠，畫面用文字卡片」，而不是「整個功能停擺」。
/// 唯一的代價是：那條「沒有 snapshot」的路徑幾乎不會被走到，所以必須有診斷
/// **刻意**走它（刪檔再讀）。
///
/// **為甚麼要自己控制檔案大小**：G5 的預算是「10 個休眠 tab 的磁碟 < 30MB」。
/// 而視窗截圖是 2360×1392 的 PNG —— 一張充滿雜訊的頁面可以到 8MB 以上。
/// 所以寫入時逐級縮小，直到 3MB 以下為止（見 `write`）。
@MainActor
public final class SnapshotStore {

    /// 一次寫入的結果。`downscaled` 是診斷要看的東西：
    /// 「這張圖是不是被縮過」比「這張圖幾多 pixels」更直接對應預算。
    public struct Record: Equatable, Sendable {
        public let name: String
        public let bytes: Int
        public let width: Int
        public let height: Int
        /// 縮過幾多次（0 = 原尺寸）。每一次都是寬度減半。
        public let downscales: Int

        public var downscaled: Bool { downscales > 0 }
    }

    /// 單張上限。超過就縮，不是「不寫」—— 不寫會令使用者在還原時看到文字卡片，
    /// 而那個代價比「圖細了一點」大得多。
    public static let defaultMaxBytes = 3 * 1024 * 1024
    /// 像素寬上限（1180pt × @2x = 2360；留一點餘裕給更寬的視窗）。
    public static let defaultMaxWidth = 2400
    /// 最多留幾個檔（超過就由最舊開始刪）。
    public static let defaultMaxFiles = 40
    /// 最舊保留多久。
    public static let defaultMaxAge: TimeInterval = 7 * 24 * 60 * 60
    /// 整個目錄的硬上限。只有 `maxFiles` 不夠：40 張 × 3MB = 120MB，
    /// 而預算表寫的是 10 張 < 30MB。兩個上限一起用，任何一個先到就停。
    public static let defaultMaxTotalBytes = 60 * 1024 * 1024

    public let directory: URL
    public let maxBytes: Int
    public let maxWidth: Int
    public let maxFiles: Int
    public let maxAge: TimeInterval
    public let maxTotalBytes: Int

    /// 診斷用：這個 store 做過幾次寫入／讀取失敗。零失敗才是「一切正常」，
    /// 而「靜靜回 nil」正是最難察覺的失敗 —— 所以要有計數。
    public private(set) var writeFailures = 0
    public private(set) var readFailures = 0

    /// 預設位置：`~/Library/Application Support/Scope/Default/snapshots`。
    ///
    /// 與 `session.db` 同一個資料夾的理由：它們描述同一件事（上一次的分頁），
    /// 備份或清除的時候應該一起處理。`SCOPE_HIB_DIR` 可以蓋掉（診斷用）。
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

    /// 編碼的結果。**刻意 `Sendable`**：它唯一的用途就是由背景執行緒交回主執行緒
    /// （編碼一次 50–300ms，放在主執行緒就是一次可見的停頓）。
    public struct Encoded: Sendable, Equatable {
        public let data: Data
        public let width: Int
        public let height: Int
        public let downscales: Int
    }

    /// 把一張圖變成「符合預算的 PNG bytes」。
    ///
    /// **`nonisolated`**：`SnapshotStore` 是 `@MainActor`，但這一段只碰
    /// `CGImage` 與 `Data`，沒有任何共享狀態。C3 的 coordinator 要它在
    /// 背景佇列跑 —— 那是「單次休眠 < 100ms」這條預算的關鍵一半。
    ///
    /// 兩層上限的次序是有原因的：先夾寬度（與內容無關，只與視窗大小有關），
    /// 再夾大小（PNG 的壓縮率與內容關係太大：C0 實測純色 0.07MB、
    /// 文字頁 0.45MB、雜訊頁 8MB+）。用公式猜一個倍率一定會在某些頁面上猜錯。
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

    /// 已經編碼好的 bytes 落到磁碟。
    ///
    /// 先寫 `.tmp` 再改名：直接寫目標檔名的話，寫到一半斷電會留下一個
    /// 「看起來存在但讀不出來」的檔案 —— 而它會令 `prune` 的檔案數計算
    /// 與實際可用的快照數量不一致。
    public nonisolated static func writeEncoded(_ data: Data,
                                                directory: URL,
                                                name: String) -> Bool {
        let url = directory.appending(path: name)
        let temp = directory.appending(path: name + ".tmp")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temp, options: .atomic)
            // 目標已經存在（同一毫秒寫兩次）就先移走，`replaceItemAt` 在某些
            // 檔案系統上會因為權限位元而失敗。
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

    /// 把一張圖寫成 PNG。回 `nil` 代表「這次沒有 snapshot」——
    /// 呼叫者必須照樣休眠（D2），不可以因為冇圖就放棄。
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

        // 寫完就順手清理：不這樣做的話「40 個上限」要等到下一次寫入或下次啟動
        // 才生效，而診斷裡「寫 45 個之後剩 40 個」會變成偶爾紅。
        prune(now: now)

        return Record(name: name, bytes: encoded.data.count,
                      width: encoded.width, height: encoded.height,
                      downscales: encoded.downscales)
    }

    // MARK: - 讀

    /// 讀回一張圖。**缺失、截斷、內容不是 PNG 一律回 nil**，不 crash。
    ///
    /// 為甚麼要自己檢查 `IEND`：`NSBitmapImageRep` 對「截斷的 PNG」不一定回 nil
    /// —— 它可以解出上半截。那比「沒有圖」更差：使用者會看到一張下半部是
    /// 灰塊的頁面，而且完全沒有線索為甚麼。完整性的判斷放在解碼之前。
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

    /// 分頁關閉時把它所有快照刪掉。回傳刪了幾個（診斷要看這個數字）。
    ///
    /// 用「完整 UUID + `-`」做前綴，不是「UUID 的前幾個字」：兩個 UUID 的
    /// 前 8 個字元可以相同（實際機率低，但 `deleteAll` 誤刪是資料損失，
    /// 不是顯示問題）。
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

    /// 按三個上限清理（檔案數、年齡、總大小）。回傳刪了幾個。
    ///
    /// **年齡看檔名裡的 timestamp，不是檔案修改時間。** 檔名是我們自己寫的，
    /// 它才是「這張快照幾時拍的」；修改時間會被複製、備份還原、`touch`
    /// 改掉。只有在檔名解析不出時間時才退回修改時間（舊版本或手動放入的檔）。
    ///
    /// **最新那一個永遠不會只因為「太大」而被刪。** 否則「總大小上限」調得
    /// 比一張圖小的時候，每次寫完就立刻把自己刪掉 —— 使用者休眠 10 個分頁，
    /// 一張圖都不剩，而 log 上完全看不出原因。太老或超出檔案數就照刪。
    @discardableResult
    public func prune(now: Date = Date()) -> Int {
        let entries = fileEntries()
        guard !entries.isEmpty else { return 0 }

        let sorted = entries.sorted { $0.created > $1.created }
        var removed = 0
        var keptBytes = 0

        for (index, entry) in sorted.enumerated() {
            let tooMany = index >= maxFiles
            let tooOld = now.timeIntervalSince(entry.created) > maxAge
            let tooBig = keptBytes + entry.bytes > maxTotalBytes && index > 0
            if tooMany || tooOld || tooBig {
                if delete(named: entry.name) { removed += 1 }
            } else {
                keptBytes += entry.bytes
            }
        }
        return removed
    }

    /// 目前目錄裡的快照數（診斷用）。
    public var fileCount: Int { fileNames().count }

    /// 目前目錄佔用的 bytes（診斷用，對應預算表的「10 個 < 30MB」）。
    public var totalBytes: Int { fileEntries().reduce(0) { $0 + $1.bytes } }

    public func fileNames() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
            .filter { $0.hasSuffix(".png") }
            .sorted() ?? []
    }

    /// 測試用：目錄裡每個檔的 (名稱, bytes, 拍攝時間)。
    /// 單元測試要斷言「哪一張被留下」與「每張幾大」——沒有它就只能靠檔名猜。
    var fileEntriesForTesting: [(name: String, bytes: Int, created: Date)] {
        fileEntries().map { (name: $0.name, bytes: $0.bytes, created: $0.created) }
    }

    /// 診斷用：把整個目錄清掉。**只給診斷**，產品路徑永遠不會叫它
    /// （產品只會刪「這一個分頁的」與「過期／過多的」）。
    public func removeAllForDiagnostics() {
        for name in fileNames() { _ = delete(named: name) }
    }

    // MARK: - 內部

    private struct Entry {
        let name: String
        let bytes: Int
        /// 拍攝時間（由檔名解析）。解析不到時退回檔案修改時間。
        let created: Date
    }

    private func fileEntries() -> [Entry] {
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
                         created: Self.captureDate(fromName: url.lastPathComponent) ?? modified)
        }
    }

    /// `<tab-uuid>-<millis>.png`。
    ///
    /// 毫秒而不是秒：同一秒內連續休眠兩個分頁（C3 一次只休一個，但診斷會
    /// 連續寫）會撞名，而撞名的結果是「後寫的蓋掉前一個」—— 那在診斷裡
    /// 看起來像「寫了 10 個但只有 9 個檔」。
    static func name(tabID: UUID, now: Date) -> String {
        let millis = Int((now.timeIntervalSince1970 * 1000).rounded())
        return "\(tabID.uuidString)-\(millis).png"
    }

    /// 由檔名取回拍攝時間（`<uuid>-<millis>.png`）。解析不到回 nil。
    static func captureDate(fromName name: String) -> Date? {
        guard name.hasSuffix(".png") else { return nil }
        let stem = String(name.dropLast(4))
        guard let dash = stem.lastIndex(of: "-") else { return nil }
        let digits = stem[stem.index(after: dash)...]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let millis = Double(digits) else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }

    /// PNG 完整性：最後 12 bytes 一定是 IEND chunk（長度 0 + "IEND" + CRC）。
    ///
    /// 只檢查「有沒有 IEND」，不驗 CRC32 —— 我們要擋的是「截斷」，
    /// 不是「惡意損壞」。CRC 驗證要寫一個完整的 PNG parser，而這個檔案的
    /// 唯一生產者是我們自己。
    static func looksLikeCompletePNG(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let tail = data.suffix(12)
        // bytes 4..<8 是 "IEND"
        guard tail.count == 12 else { return false }
        let magic = Array(tail)[4..<8]
        return magic == [0x49, 0x45, 0x4E, 0x44]  // I E N D
    }

    nonisolated static func pngData(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }

    /// 等比縮到指定寬度。用 sRGB 8-bit RGBA，與 PNG 的來源一致。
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
