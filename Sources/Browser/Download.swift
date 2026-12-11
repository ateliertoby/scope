import Foundation
import Observation

public enum DownloadPhase: String, Sendable, Equatable {
    /// 包括已開始但一個 byte 都未到。
    case inProgress
    /// 已經送出取消，但引擎還未確認；檔案可能仍然在寫。
    case cancelling
    case completed
    case cancelled
    case failed

    public var isTerminal: Bool {
        self == .completed || self == .cancelled || self == .failed
    }
}

/// 一個下載項目。`totalBytes`／`speed` 為負數代表**未知**，不是 0。
public struct Download: Identifiable, Equatable, Sendable {

    /// `CefDownloadItem::GetId()`。同一個 app 執行期內唯一。
    public let id: UInt32

    /// 發起下載的分頁。
    public let tabID: UUID

    /// 消毒後的檔名，不是完整路徑。
    public var filename: String

    /// 最終路徑。取消／失敗時要連同 `.crdownload` 一起清掉。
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

    /// 0…1；總大小未知時是 nil。
    public var fraction: Double? {
        guard totalBytes > 0, receivedBytes >= 0 else { return nil }
        return min(max(Double(receivedBytes) / Double(totalBytes), 0), 1)
    }

    /// 總大小或速度未知、或速度不足 1 KB/s 時是 nil。
    public var remainingSeconds: Int? {
        guard totalBytes > 0, speed > 1024, receivedBytes < totalBytes else { return nil }
        return Int((totalBytes - receivedBytes) / speed)
    }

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
                // 沒有 `Content-Length` 時仍然顯示已收了多少。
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

    /// 安全邊界：把伺服器給的名字消毒成單一檔名，不可以指去別的目錄。`.`、`..` 與空字串改用 `download`。
    public static func sanitize(_ suggested: String) -> String {
        var name = suggested
        // 換成底線而不是刪掉，減少不同檔案撞名。
        name = name.replacingOccurrences(of: "/", with: "_")
        name = name.replacingOccurrences(of: ":", with: "_")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "." || name == ".." || name.isEmpty { return "download" }
        return name
    }

    /// `file.bin` → `file (1).bin`。只取**最後一個**副檔名：`archive.tar.gz` → `archive.tar (1).gz`。
    public static func uniqueName(suggested: String, exists: (String) -> Bool) -> String {
        let name = sanitize(suggested)
        guard exists(name) else { return name }

        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        // 沒有 base 的名字不拆，避免空字串。
        let stem = base.isEmpty ? name : base
        let suffix = ext.isEmpty ? "" : ".\(ext)"

        for index in 1...10_000 {
            let candidate = "\(stem) (\(index))\(suffix)"
            if !exists(candidate) { return candidate }
        }
        // 序號用盡時仍然要回一個可用的名字。
        return "\(stem) (\(UUID().uuidString.prefix(8)))\(suffix)"
    }
}

// MARK: - 清單

/// 下載清單。關掉分頁不會令下載消失。
@Observable
@MainActor
public final class DownloadCenter {

    /// 最新的在前面。
    public private(set) var items: [Download] = []

    @ObservationIgnored
    public var onChange: (() -> Void)?

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `SCOPE_DOWNLOADS_DIR` 可覆寫：寫入 `~/Downloads` 會觸發權限提示，自動化診斷無法按「允許」。
    public static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["SCOPE_DOWNLOADS_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Downloads")
    }

    /// 目錄不存在就建立。不在 `init` 做，避免建立 store 就有副作用。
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

    /// 決定路徑（含同名後綴）。
    public func planDestination(suggestedName: String) -> (name: String, url: URL) {
        let unique = DownloadNaming.uniqueName(suggested: suggestedName) { candidate in
            // `.crdownload` 也當成已佔用，避免兩個下載互相覆蓋暫存檔。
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

    /// 找不到 id 就忽略（更新可能在下載開始之前就到）。回傳有沒有真的改動。
    @discardableResult
    public func update(id: UInt32,
                       receivedBytes: Int64,
                       totalBytes: Int64,
                       speed: Int64,
                       phase: DownloadPhase) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        var item = items[index]
        // 已經進入終態就不再改：遲到的更新不可以令進度倒退。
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

    /// 只清項目，不碰檔案。
    public func clearFinished() {
        let before = items.count
        items.removeAll { $0.phase.isTerminal }
        if items.count != before { onChange?() }
    }
}
