import Browser
import Foundation

/// 會話寫入的政策層：幾時寫、寫失敗怎麼辦。
@MainActor
final class SessionCoordinator {

    static let defaultDebounce: TimeInterval = 5

    let path: String
    private let store: SessionStore?
    private let debounce: TimeInterval
    private let snapshot: @MainActor () -> SessionSnapshot
    private let queue = DispatchQueue(label: "app.scope.session", qos: .utility)

    /// 已排定的寫入代號（`nil` = 沒有排）。用代號，`flush()` 之後未執行的排程才會失效。
    private var pendingFlush: Int?
    private var generation = 0
    private var isDirty = false
    private var isTracking = false

    /// 最近一次寫入失敗的原因；寫不進去在畫面上看不出來。
    private(set) var lastError: String?
    private(set) var saveCount = 0

    init(path: String = SessionStore.defaultURL().path,
         debounce: TimeInterval? = nil,
         enabled: Bool = true,
         snapshot: @escaping @MainActor () -> SessionSnapshot) {
        self.path = path
        self.snapshot = snapshot
        self.debounce = debounce
            ?? ProcessInfo.processInfo.environment["SCOPE_SESSION_DEBOUNCE"]
                .flatMap(TimeInterval.init)
            ?? Self.defaultDebounce

        // `enabled == false` 連檔案都不開：不讀也不寫使用者的會話。
        var opened: SessionStore?
        var failure: String?
        if enabled {
            do {
                opened = try SessionStore(path: path)
            } catch {
                failure = "\(error)"
            }
        }
        store = opened
        lastError = failure
        if let failure {
            NSLog("[scope] 會話資料庫無法開啟（%@）：%@", path, failure)
        }
    }

    // MARK: - 讀

    /// `nil` = 讀不到（第一次啟動或檔案壞了）。
    func load() -> SessionSnapshot? {
        guard let store else { return nil }
        return queue.sync { store.load() }
    }

    var schemaVersionOnDisk: Int? {
        guard let store else { return nil }
        return queue.sync { store.schemaVersionOnDisk() }
    }

    // MARK: - 歷史

    /// 非同步，不等磁碟。只記 `http(s)`。
    func recordHistory(url: URL, title: String) {
        guard let store, HistoryRanker.shouldRecord(url: url) else { return }
        let raw = url.absoluteString
        queue.async {
            do {
                try store.recordHistory(url: raw, title: title)
            } catch {
                NSLog("[scope] 歷史寫入失敗：%@", "\(error)")
            }
        }
    }

    /// 標題晚到時補上（不算一次造訪）。
    func updateHistoryTitle(url: URL, title: String) {
        guard let store, !title.isEmpty, HistoryRanker.shouldRecord(url: url) else { return }
        let raw = url.absoluteString
        queue.async {
            try? store.updateHistoryTitle(url: raw, title: title)
        }
    }

    /// **同步**：本機索引查詢很快，也不必處理舊結果比新查詢晚到。
    /// 排在同一個串行隊列上，一定讀得到之前 `recordHistory` 寫入的行。
    func searchHistory(query: String, limit: Int = 6) -> [HistoryEntry] {
        guard let store else { return [] }
        return queue.sync {
            (try? store.searchHistory(query: query, limit: limit)) ?? []
        }
    }

    // MARK: - 寫

    /// **一定要在恢復完成之後**，否則會寫入恢復到一半的清單。
    func startTracking() {
        isTracking = true
    }

    /// **合併式節流**，不是 debounce：連續操作時仍會定期寫入，crash 最多失去一個間隔。
    func noteChange() {
        guard isTracking else { return }
        isDirty = true
        guard pendingFlush == nil else { return }
        generation += 1
        let token = generation
        pendingFlush = token
        // **不用 `Timer`**：啟動階段加入 `RunLoop.main` 的 timer 在 CEF 的訊息泵下可能不會觸發。
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingFlush == token else { return }
                self.pendingFlush = nil
                guard self.isDirty else { return }
                self.write(cleanExit: false)
            }
        }
    }

    /// `cleanExit: true` 只用在正常退出。**同步**：非同步的工作會在 `NSApp.terminate` 之後被殺掉。
    func flush(cleanExit: Bool) {
        pendingFlush = nil
        isDirty = false
        write(cleanExit: cleanExit)
    }

    private func write(cleanExit: Bool) {
        guard let store else { return }
        var value = snapshot()
        value.cleanExit = cleanExit

        let failure: String? = queue.sync {
            do {
                try store.save(value)
                return nil
            } catch {
                return "\(error)"
            }
        }
        if let failure {
            lastError = failure
            NSLog("[scope] 會話寫入失敗：%@", failure)
        } else {
            lastError = nil
            saveCount += 1
        }
    }
}
