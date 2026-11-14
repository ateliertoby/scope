import Foundation

/// 一個數值的三種狀態。
///
/// 為什麼不是 `Double?`：C5 已經吃過一次虧（新分頁在 0 秒被判定「已載入」）。
/// 「量到 0」與「量不到」在診斷場景裡是完全不同的結論，前者可能是「這個 tab
/// 真的沒在用 CPU」，後者可能是「握手未完成」或「renderer 死了」。
/// 用列舉強迫每一處顯示都要處理三態，就不會有人把 `nil` 當 `0` 印出來。
public enum MeasurementState: String, Sendable, Equatable {
    /// 這個 tab 還沒有任何 pid（握手未完成、或瀏覽器還沒建立）。
    case pending
    /// 有 pid，而且進程都還活著。
    case ok
    /// 曾經有 pid，但現在一個都不在了（renderer 被換掉或死了）。
    case stale
    /// 這個分頁休眠了 —— **沒有 renderer 是預期之內**，不是故障。
    ///
    /// 為甚麼一定要有第四態：休眠之後 browser 被關掉、pid 歸零，用 `pending`
    /// 表示會令面板寫「等待」（握手未完成），用 `stale` 會寫「已停止」
    /// （renderer 死了）。兩者都是**故障**的語義，而休眠是正常狀態 ——
    /// 混在一起之後，查泄漏時會見到一堆假故障，而那些假故障會蓋住真的。
    case hibernated
}

/// 一個進程在某一刻的資源用量。
public struct ProcessResource: Sendable, Equatable {
    public let pid: Int32
    /// `ProcessSampler.Role` 的字串值（renderer／gpu／network／storage／utility）。
    public let role: String
    /// nil 代表「這一個樣本沒有 CPU 數字」—— 第一個樣本沒有前值可以相減。
    public let cpuPercent: Double?
    public let footprintBytes: UInt64

    public init(pid: Int32, role: String, cpuPercent: Double?, footprintBytes: UInt64) {
        self.pid = pid
        self.role = role
        self.cpuPercent = cpuPercent
        self.footprintBytes = footprintBytes
    }
}

/// 歸因需要知道的 tab 身份。刻意不含 `TabModel`（那是 `@MainActor` 的 class），
/// 這一層只收值，所以可以脫離主執行緒測試。
public struct TabIdentity: Sendable, Equatable {
    public let id: UUID
    public let browserID: Int
    public let title: String
    /// 這個分頁現在沒有引擎（休眠中／啟動時未載入）。
    /// 由殼層明確標記，**不由歸因層猜** —— 「browserID == 0」也可以是
    /// 「握手未完成」，兩者要分得開。
    public let isHibernated: Bool

    public init(id: UUID, browserID: Int, title: String, isHibernated: Bool = false) {
        self.id = id
        self.browserID = browserID
        self.title = title
        self.isHibernated = isHibernated
    }
}

/// 一個 tab 的資源用量（已歸因、已攤分）。
public struct TabResource: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String
    /// nil = 未量到（見 `state`）。
    public let cpuPercent: Double?
    public let footprintBytes: UInt64?
    public let processCount: Int
    /// 至少一個 pid 同時服務其他 tab。這時的數字是攤分出來的，不是量出來的。
    public let isShared: Bool
    public let state: MeasurementState
}

/// 沒有歸屬的資源。
///
/// 一定要分開列：這部分不是「誤差」，是實實在在的記憶體（GPU 往往比任何一個
/// renderer 都大）。把它攤給 tab 會令排行失真，把它丟掉會令總數對不上。
public struct UnattributedResource: Sendable, Equatable {
    /// 活著但沒有任何 tab 認領的 renderer（spare／預載）。
    public let rendererPIDs: [Int32]
    public let rendererBytes: UInt64
    public let gpuBytes: UInt64
    public let networkBytes: UInt64
    public let storageBytes: UInt64
}

/// 一次取樣的完整結果。
public struct ResourceReport: Sendable {
    public let tabs: [TabResource]
    public let unattributed: UnattributedResource
    /// 所有 renderer 的記憶體合計（含未歸屬）。
    public let allRendererBytes: UInt64
    /// 已分給 tab 的 renderer 記憶體合計（攤分前，不會重複計）。
    public let attributedRendererBytes: UInt64

    /// 歸因有沒有漏或重複。兩個數字必須相等。
    ///
    /// 這是整個 C1 最重要的一條不變式：它同時捉「漏算」（某個進程沒被歸到）
    /// 與「重複算」（攤分時把同一個 pid 算給兩個 tab 各一份）。
    public var isConsistent: Bool {
        attributedRendererBytes + unattributed.rendererBytes == allRendererBytes
    }

    /// 按 CPU 排序，未量到的排最後。
    public func rankedByCPU() -> [TabResource] {
        tabs.sorted { lhs, rhs in
            let left = lhs.cpuPercent ?? -1
            let right = rhs.cpuPercent ?? -1
            if left != right { return left > right }
            return (lhs.footprintBytes ?? 0) > (rhs.footprintBytes ?? 0)
        }
    }

    /// 按記憶體排序，未量到的排最後。
    public func rankedByFootprint() -> [TabResource] {
        tabs.sorted { lhs, rhs in
            let left = lhs.footprintBytes ?? 0
            let right = rhs.footprintBytes ?? 0
            if left != right { return left > right }
            return (lhs.cpuPercent ?? -1) > (rhs.cpuPercent ?? -1)
        }
    }
}

/// 把「一堆進程」對應到「一堆 tab」。
///
/// 輸入全部是值，所以這個函式可以完全脫離 CEF、脫離主執行緒測試。
/// 這也是 M2 D3 選 C struct 而不是 `NSDictionary` 的原因：同樣的聚合邏輯
/// 在 Swift 這邊是純函式。
public enum ResourceAttribution {

    public static func build(tabs: [TabIdentity],
                             mapping: [Int: [Int32]],
                             processes: [ProcessResource],
                             previouslyMapped: Set<Int> = []) -> ResourceReport {
        var byPID: [Int32: ProcessResource] = [:]
        for process in processes {
            byPID[process.pid] = process
        }

        // 一個 pid 服務幾個 tab —— 攤分的分母。
        var tabsPerPID: [Int32: Int] = [:]
        for tab in tabs {
            for pid in Set(mapping[tab.browserID] ?? []) where byPID[pid] != nil {
                tabsPerPID[pid, default: 0] += 1
            }
        }

        var assignedPIDs = Set<Int32>()
        var resources: [TabResource] = []

        for tab in tabs {
            let declared = Set(mapping[tab.browserID] ?? [])
            let alive = declared.filter { byPID[$0] != nil }

            let state: MeasurementState
            if tab.isHibernated {
                // 休眠：沒有進程是**正確答案**。這一個分支要放在最前面，
                // 否則下面的 `previouslyMapped` 會把它判成 `stale`。
                state = .hibernated
            } else if declared.isEmpty {
                // 「從來沒有」與「曾經有、之後消失」一定要分開：
                // 前者是握手未完成（等就好），後者是 renderer 死了（要處理）。
                // 映射表中的 pid 會被定期清掉，所以不能只靠「有沒有 pid」判斷。
                state = previouslyMapped.contains(tab.browserID) ? .stale : .pending
            } else if alive.isEmpty {
                state = .stale
            } else {
                state = .ok
            }

            var footprint: UInt64 = 0
            var cpuTotal: Double = 0
            var hasCPU = false
            var shared = false

            for pid in alive {
                guard let process = byPID[pid] else { continue }
                assignedPIDs.insert(pid)
                let share = UInt64(max(tabsPerPID[pid] ?? 1, 1))
                footprint += process.footprintBytes / share
                if let cpu = process.cpuPercent {
                    cpuTotal += cpu / Double(share)
                    hasCPU = true
                }
                if (tabsPerPID[pid] ?? 1) > 1 { shared = true }
            }

            resources.append(TabResource(
                id: tab.id,
                title: tab.title,
                cpuPercent: hasCPU ? cpuTotal : nil,
                footprintBytes: state == .ok ? footprint : nil,
                processCount: alive.count,
                isShared: shared,
                state: state
            ))
        }

        let renderers = processes.filter { $0.role == "renderer" }
        let unattributedRenderers = renderers.filter { !assignedPIDs.contains($0.pid) }

        // 已分給 tab 的記憶體要在**攤分前**合計，否則「兩個 tab 各拿一半」
        // 會被算成一份，`isConsistent` 就會永遠成立而失去意義。
        let attributedBytes = renderers
            .filter { assignedPIDs.contains($0.pid) }
            .reduce(UInt64(0)) { $0 + $1.footprintBytes }

        let unattributed = UnattributedResource(
            rendererPIDs: unattributedRenderers.map(\.pid).sorted(),
            rendererBytes: unattributedRenderers.reduce(UInt64(0)) { $0 + $1.footprintBytes },
            gpuBytes: sum(processes, role: "gpu"),
            networkBytes: sum(processes, role: "network"),
            storageBytes: sum(processes, role: "storage")
        )

        return ResourceReport(
            tabs: resources,
            unattributed: unattributed,
            allRendererBytes: renderers.reduce(UInt64(0)) { $0 + $1.footprintBytes },
            attributedRendererBytes: attributedBytes
        )
    }

    private static func sum(_ processes: [ProcessResource], role: String) -> UInt64 {
        processes.filter { $0.role == role }.reduce(UInt64(0)) { $0 + $1.footprintBytes }
    }
}
