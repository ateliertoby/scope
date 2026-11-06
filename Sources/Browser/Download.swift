import Foundation
import Observation

/// 一次下載的狀態。
public enum DownloadPhase: String, Sendable, Equatable {
    /// 正在下載（包括「已開始但一個 byte 都未到」）。
    case inProgress
    /// 我們已經送出取消，但引擎還未確認。**不是** `cancelled`：
    /// 檔案可能仍然在寫，UI 若立即說「已取消」，使用者會去開一個未完成的檔案。
    case cancelling
    case completed
    case cancelled
    case failed

    public var isTerminal: Bool {
        self == .completed || self == .cancelled || self == .failed
    }
}

/// 一個下載項目。
///
/// 三個「未知」用負數表示（`totalBytes < 0`、`speed < 0`），與
/// `ResourceSample` 的 `bytes` 用同一個約定：**未知不是 0**。0 會令進度條
/// 顯示「已完成 0%」、令剩餘時間顯示「0 秒」，兩者都是錯的但看起來很正常。
public struct Download: Identifiable, Equatable, Sendable {

    /// CEF 的 download id（`CefDownloadItem::GetId()`）。同一個 app 執行期內唯一。
    public let id: UInt32

    /// 由哪一個分頁發起。下載本身是 app 級別的資源，但「在哪裡按的」對使用者有用。
    public let tabID: UUID

    /// 顯示用的檔名（`suggested_name` 消毒後的結果，不是完整路徑）。
    public var filename: String

    /// 我們決定的最終路徑。取消／失敗時要連同 `.crdownload` 一起清掉的就是它。
    public var destination: String

    public var receivedBytes: Int64
    /// 負數 = 伺服器沒有給 `Content-Length`。
    public var totalBytes: Int64
    /// bytes/秒。負數 = 未開始或已停止。
    public var speed: Int64

    public var phase: DownloadPhase

    public init(id: UInt32,
                tabID: UUID,
                filename: String,
                destination: String,
                receivedBytes: Int64 = 0,
                totalBytes: Int64 = -1,
                speed: Int64 = -1,
                phase: DownloadPhase = .inProgress) {
        self.id = id
        self.tabID = tabID
        self.filename = filename
        self.destination = destination
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.speed = speed
        self.phase = phase
    }

    /// 0…1；總大小未知時是 nil（給進度條用「不確定」動畫，不是 0%）。
    public var fraction: Double? {
        guard totalBytes > 0, receivedBytes >= 0 else { return nil }
        return min(max(Double(receivedBytes) / Double(totalBytes), 0), 1)
    }

    /// 剩餘秒數；總大小或速度未知時是 nil。
    ///
    /// 速度太慢（< 1 KB/s）時也回 nil：除以一個接近 0 的數會得到
    /// 「剩 99 小時」這種假精確，比不顯示更差。
    public var remainingSeconds: Int? {
        guard totalBytes > 0, speed > 1024, receivedBytes < totalBytes else { return nil }
        return Int((totalBytes - receivedBytes) / speed)
    }

    /// 副標題。**每一種「沒有數字」都要說得出話**，否則使用者見到空白列。
    public var detailText: String {
        switch phase {
        case .cancelling:
            return "正在取消…"
        case .cancelled:
            return "已取消"
        case .failed:
            return "下載失敗"
        case .completed:
            return formatByteCount(UInt64(max(totalBytes, receivedBytes)))
        case .inProgress:
            var parts: [String] = []
            if totalBytes > 0 {
                parts.append("\(formatByteCount(UInt64(max(receivedBytes, 0))))／\(formatByteCount(UInt64(totalBytes)))")
            } else {
                // 沒有 Content-Length 時仍然要顯示「已經收了多少」。
                parts.append(formatByteCount(UInt64(max(receivedBytes, 0))))
            }
            if speed > 0 {
                parts.append("\(formatByteCount(UInt64(speed)))/s")
            }
            if let remaining = remainingSeconds {
                parts.append(Self.format(remaining: remaining))
            }
            return parts.joined(separator: " · ")
        }
    }

    static func format(remaining seconds: Int) -> String {
        if seconds < 60 { return "剩 \(max(seconds, 0)) 秒" }
        if seconds < 3600 { return "剩 \(seconds / 60) 分 \(seconds % 60) 秒" }
        return "剩 \(seconds / 3600) 小時 \((seconds % 3600) / 60) 分"
    }
}

// MARK: - 命名

public enum DownloadNaming {

    /// 把伺服器給的名字消毒成一個安全檔名。
    ///
    /// 三件事必須做，缺一件就會出現「檔案不見了」或「存到別的目錄」：
    /// 1. 去掉路徑分隔符（`/`）—— 否則 `suggested_name` 可以帶我們去寫別的目錄
    /// 2. 去掉 `..`（同樣理由）
    /// 3. 空字串要有 fallback —— 空檔名在 APFS 上建立會失敗，而錯誤發生在
    ///    下載「開始」之後，使用者只見到「下載失敗」四個字
    public static func sanitize(_ suggested: String) -> String {
        var name = suggested
        // 只取最後一段，把所有分隔符都變成底線（不刪字，避免兩個不同檔案
        // 消毒之後撞成同一個名字）。
        name = name.replacingOccurrences(of: "/", with: "_")
        name = name.replacingOccurrences(of: ":", with: "_")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "." || name == ".." || name.isEmpty { return "download" }
        return name
    }

    /// `file.bin` → `file (1).bin` → `file (2).bin` …
    ///
    /// `exists` 由呼叫者提供（真實是 `FileManager`，測試是一個 Set），
    /// 這樣「同名第 3 次」這種邊界不需要真的建檔就可以驗。
    ///
    /// 只取**最後一個**副檔名：`archive.tar.gz` → `archive.tar (1).gz`，
    /// 與 Safari／Finder 一致。取全部副檔名會得到 `archive (1).tar.gz`，
    /// 看起來更靚，但它與系統其他地方的命名不同，而「同一個資料夾裡兩個
    /// 不同規則的名字」比任何一個規則都難解釋。
    public static func uniqueName(suggested: String, exists: (String) -> Bool) -> String {
        let name = sanitize(suggested)
        guard exists(name) else { return name }

        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        // 隱藏檔（`.gitignore`）沒有「base」，硬拆會得到空字串。
        let stem = base.isEmpty ? name : base
        let suffix = ext.isEmpty ? "" : ".\(ext)"

        for index in 1...10_000 {
            let candidate = "\(stem) (\(index))\(suffix)"
            if !exists(candidate) { return candidate }
        }
        // 一萬個同名檔案在同一個資料夾，已經不是命名問題了。
        // 仍然要回一個可以用的名字，而不是 crash 或回空字串。
        return "\(stem) (\(UUID().uuidString.prefix(8)))\(suffix)"
    }
}

// MARK: - 清單

/// 下載清單。
///
/// 住在 store 而不是窗口：下載是 app 級別的資源（關掉分頁不應該令下載消失）。
/// 但這一版只有一個視窗，所以「store 級別」與「app 級別」暫時等價 ——
/// 這一條寫在這裡，是為了將來真的開第二個視窗時有人會見到。
@Observable
@MainActor
public final class DownloadCenter {

    /// 最新的在前面（與 Chrome 的下載頁一致）。
    public private(set) var items: [Download] = []

    @ObservationIgnored
    public var onChange: (() -> Void)?

    /// 存到哪裡。測試用 `SCOPE_DOWNLOADS_DIR` 指去暫存目錄：
    /// 一來避免 macOS 的「取用 Downloads 資料夾」權限提示，
    /// 二來斷言「檔案大小對不對」時不會撞到使用者自己的同名檔案。
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// 預設的下載位置。
    ///
    /// `SCOPE_DOWNLOADS_DIR` 不是「測試用後門」而是必要的：寫入 `~/Downloads`
    /// 會觸發 macOS 的資料夾權限提示，而在自動化診斷裡沒有人可以按「允許」——
    /// 於是測試會卡在一個看起來像「下載沒有開始」的狀態。
    public static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["SCOPE_DOWNLOADS_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Downloads")
    }

    /// 目錄不存在就建立。**不在 `init` 做**：建立目錄是有副作用的事，
    /// 而 `TabStore` 在單元測試裡會被建立幾十次；把副作用留在真正要下載時，
    /// 測試就不會在使用者的家目錄留下一堆空資料夾。
    public func ensureDirectory() {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            NSLog("[scope] 建立下載目錄失敗 %@：%@", directory.path, "\(error)")
        }
    }

    public var activeCount: Int {
        items.filter { !$0.phase.isTerminal }.count
    }

    public var hasFinished: Bool {
        items.contains { $0.phase.isTerminal }
    }

    public func item(id: UInt32) -> Download? {
        items.first { $0.id == id }
    }

    /// 為一次新下載決定路徑（含同名後綴）。
    public func planDestination(suggestedName: String) -> (name: String, url: URL) {
        let unique = DownloadNaming.uniqueName(suggested: suggestedName) { candidate in
            // `.crdownload` 也要當成「已佔用」：Chromium 正在寫的那個檔案
            // 仍然叫 `<name>.crdownload`，若我們把新下載指去同一個名字，
            // 兩個下載會互相覆蓋暫存檔。
            FileManager.default.fileExists(atPath: directory.appending(path: candidate).path)
                || FileManager.default.fileExists(
                    atPath: directory.appending(path: candidate + ".crdownload").path)
        }
        return (unique, directory.appending(path: unique))
    }

    public func begin(id: UInt32, tabID: UUID, suggestedName: String) -> Download {
        let plan = planDestination(suggestedName: suggestedName)
        let download = Download(id: id, tabID: tabID, filename: plan.name,
                                destination: plan.url.path)
        items.insert(download, at: 0)
        onChange?()
        return download
    }

    /// 引擎回報進度。找不到 id 就忽略 —— 那是「開始之前就收到更新」的情形
    /// （CEF 文件明言 `OnDownloadUpdated` 可能在 `OnBeforeDownload` 之前到）。
    ///
    /// 回傳「有沒有真的改動」，讓呼叫者決定要不要通知 UI：
    /// 一次 5MB 的下載會收到幾百次更新，其中大部分是同樣的百分比。
    @discardableResult
    public func update(id: UInt32,
                       receivedBytes: Int64,
                       totalBytes: Int64,
                       speed: Int64,
                       phase: DownloadPhase) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        var item = items[index]
        // 已經進入終態就不再改。
        //
        // 這是防禦性的，不是因為觀察到 CEF 亂送：實測最後一次更新就是
        // `complete=1`。但下載的更新可以在 `OnBeforeDownload` **之前**就到
        // （trace 第一行就是 `received=0`），代表這條路的時序沒有嚴格保證；
        // 一旦有遲到的更新，畫面上就會出現「100% 又跳回 93%」這種
        // 沒有錯誤訊息、無法重現的錯。
        guard !item.phase.isTerminal else { return false }

        let changed = item.receivedBytes != receivedBytes
            || item.totalBytes != totalBytes
            || item.speed != speed
            || item.phase != phase
        guard changed else { return false }

        item.receivedBytes = receivedBytes
        item.totalBytes = totalBytes
        item.speed = speed
        item.phase = phase
        items[index] = item
        onChange?()
        return true
    }

    public func markCancelling(id: UInt32) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard !items[index].phase.isTerminal else { return }
        items[index].phase = .cancelling
        items[index].speed = -1
        onChange?()
    }

    /// 清掉所有已結束的項目（不碰檔案）。
    public func clearFinished() {
        let before = items.count
        items.removeAll { $0.phase.isTerminal }
        if items.count != before { onChange?() }
    }
}
