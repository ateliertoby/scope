import Browser
import Foundation

/// 會話寫入的政策層：**幾時寫、寫失敗怎麼辦**。
///
/// 分開成一個型別的理由不是「整齊」，而是測試與診斷都需要一個不是視窗的
/// 入口：`SCOPE_SESSION_TEST` 要能「強制寫一次然後由另一個連線讀回來」，
/// 若寫入邏輯埋在 `BrowserWindowController` 的 `storeDidChange` 裡，
/// 那一條就永遠只能靠「開五個分頁再看」來驗。
@MainActor
final class SessionCoordinator {

    static let defaultDebounce: TimeInterval = 5

    let path: String
    private let store: SessionStore?
    private let debounce: TimeInterval
    private let snapshot: @MainActor () -> SessionSnapshot
    private let queue = DispatchQueue(label: "app.scope.session", qos: .utility)

    /// 已排定的「稍後寫入」代號（`nil` = 沒有排）。
    ///
    /// 用代號而不是 boolean：`flush()` 之後那個還未執行的排程必須失效，
    /// 否則它會在**下一次變更**之後忽然提前觸發，把「五秒」變成「不定的幾秒」。
    /// 資料仍然是對的，但那個時間差會令「為什麼這麼快又寫了一次」無法解釋。
    private var pendingFlush: Int?
    private var generation = 0
    private var isDirty = false
    private var isTracking = false

    /// 最近一次寫入失敗的原因。診斷會印出來 —— 一個永遠寫不進去的會話
    /// 在畫面上完全看不出來（功能「看起來」正常）。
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

        // `enabled == false` 連檔案都不開：診斷檯（`SCOPE_*_TEST`）不應該
        // 讀到上一次診斷留下的分頁，也不應該把它的測試分頁寫進使用者的會話。
        // 這一條是被回歸測試逼出來的：加咗 C4 之後，每一節診斷都「恢復」
        // 上一節留下的 12、17、21 個分頁，於是假設「一開始只有一個分頁」的
        // 斷言全部連鎖失敗 —— 而產品本身是對的。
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

    /// 啟動時讀一次。回 `nil` 代表「讀不到」（第一次啟動、或者檔案壞了）。
    func load() -> SessionSnapshot? {
        guard let store else { return nil }
        return queue.sync { store.load() }
    }

    var schemaVersionOnDisk: Int? {
        guard let store else { return nil }
        return queue.sync { store.schemaVersionOnDisk() }
    }

    // MARK: - 歷史（M4 M1）

    /// 記一次造訪。非同步：導航完成的回呼不應該等磁碟。
    /// 只記 `http(s)`（`HistoryRanker.shouldRecord`），其餘靜靜略過。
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

    /// 網址欄補全。**同步**：有索引的本機查詢在 1ms 以內，而非同步的話每打
    /// 一個字都要處理「舊查詢的結果比新查詢晚到」—— 這裡用不著那份複雜度。
    /// 它排在同一個串行隊列上，所以一定讀得到之前 `recordHistory` 寫入的行。
    func searchHistory(query: String, limit: Int = 6) -> [HistoryEntry] {
        guard let store else { return [] }
        return queue.sync {
            (try? store.searchHistory(query: query, limit: limit)) ?? []
        }
    }

    // MARK: - 寫

    /// 恢復完成之後才開始追蹤。
    ///
    /// **這個順序很重要**：恢復時每建一個分頁都會發一次變更通知，
    /// 若追蹤已經開始，就會排一次「五秒後寫入」—— 寫的內容是恢復到一半的
    /// 清單。使用者若在那一秒 crash，下次啟動就會少幾個分頁，而原因是
    /// 我們自己寫了一份殘缺的快照。
    func startTracking() {
        isTracking = true
    }

    /// 有東西變了。**合併式節流**，不是純 debounce。
    ///
    /// 純 debounce（每次變更都重設計時器）聽起來更「省」，但它有一個
    /// 真實的失敗模式：使用者連續切分頁／打字半小時，就永遠不會寫入，
    /// 而 crash 之後失去的是**整段**會話。這裡改成「第一次變更排一個
    /// 五秒後的寫入，之後的變更只更新內容」—— 最壞情況是每五秒寫一次，
    /// 而任何時候 crash 都最多失去五秒。
    func noteChange() {
        guard isTracking else { return }
        isDirty = true
        guard pendingFlush == nil else { return }
        generation += 1
        let token = generation
        pendingFlush = token
        // **用 `DispatchQueue.main` 而不是 `Timer`。**
        //
        // 第一版是 `Timer(timeInterval:…)` + `RunLoop.main.add(_:forMode: .common)`。
        // 實測（`SCOPE_SESSION_DEBOUNCE=1`，等 5 秒）：日誌有「排定 timer」，
        // 但「timer 響了」永遠不出現 —— 那個計時器在這個 app 的啟動階段
        // 加入 run loop 之後就沒有再被觸發（同一個 run loop 上其他診斷用的
        // 是 `Timer.scheduledTimer`，而且都在啟動完成之後才排）。
        // `DispatchQueue.main.asyncAfter` 由主隊列負責，不依賴 run loop mode，
        // 而本專案其他診斷已經在用同一條路。
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingFlush == token else { return }
                self.pendingFlush = nil
                guard self.isDirty else { return }
                self.write(cleanExit: false)
            }
        }
    }

    /// 立刻寫一次。`cleanExit: true` 只用在 ⌘Q。
    ///
    /// **同步**：非同步的工作會在 `NSApp.terminate` 之後被殺掉，而那正好是
    /// 最需要寫入的一刻。一次寫入是幾毫秒，換來「正常退出一定記得」。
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
