import Foundation

/// 量測狀態。「量到 0」與「量不到」是不同的結論，不可以混為一談。
public enum MeasurementState: String, Sendable, Equatable {
    /// 還沒有任何 pid（握手未完成、或瀏覽器還沒建立）。
    case pending
    /// 有 pid，而且至少一個進程還活著。
    case ok
    /// 曾經有 pid，但現在一個都不在（renderer 被換掉或死了）。
    case stale
    /// 分頁休眠了：沒有 renderer 是預期之內，不是故障。
    case hibernated
}

public struct ProcessResource: Sendable, Equatable {
    public let pid: Int32
    /// `ProcessSampler.Role` 的字串值。
    public let role: String
    /// nil = 沒有 CPU 數字（第一個樣本沒有前值可以相減）。
    public let cpuPercent: Double?
    public let footprintBytes: UInt64

    public init(pid: Int32, role: String, cpuPercent: Double?, footprintBytes: UInt64) {
        self.pid = pid
        self.role = role
        self.cpuPercent = cpuPercent
        self.footprintBytes = footprintBytes
    }
}

/// 歸因需要的 tab 身份；只收值，可以脫離主執行緒使用。
public struct TabIdentity: Sendable, Equatable {
    public let id: UUID
    public let browserID: Int
    public let title: String
    /// 沒有引擎。由殼層明確標記：`browserID == 0` 也可以是握手未完成。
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
    /// 至少一個 pid 同時服務其他 tab，數字是攤分出來的。
    public let isShared: Bool
    public let state: MeasurementState
}

/// 沒有歸屬的資源。要分開列：攤給 tab 會令排行失真，丟掉會令總數對不上。
public struct UnattributedResource: Sendable, Equatable {
    /// 沒有任何 tab 認領的 renderer（spare／預載）。
    public let rendererPIDs: [Int32]
    public let rendererBytes: UInt64
    public let gpuBytes: UInt64
    public let networkBytes: UInt64
    public let storageBytes: UInt64
}

public struct ResourceReport: Sendable {
    public let tabs: [TabResource]
    public let unattributed: UnattributedResource
    /// 所有 renderer 的記憶體合計（含未歸屬）。
    public let allRendererBytes: UInt64
    /// 已分給 tab 的 renderer 記憶體合計（攤分前，不會重複計）。
    public let attributedRendererBytes: UInt64

    /// 不變式：已歸因 ＋ 未歸屬 ＝ 總量，用來捉漏算與重複算。
    public var isConsistent: Bool {
        attributedRendererBytes + unattributed.rendererBytes == allRendererBytes
    }

    /// 未量到的排最後。
    public func rankedByCPU() -> [TabResource] {
        tabs.sorted { lhs, rhs in
            let left = lhs.cpuPercent ?? -1
            let right = rhs.cpuPercent ?? -1
            if left != right { return left > right }
            return (lhs.footprintBytes ?? 0) > (rhs.footprintBytes ?? 0)
        }
    }

    /// 未量到的排最後。
    public func rankedByFootprint() -> [TabResource] {
        tabs.sorted { lhs, rhs in
            let left = lhs.footprintBytes ?? 0
            let right = rhs.footprintBytes ?? 0
            if left != right { return left > right }
            return (lhs.cpuPercent ?? -1) > (rhs.cpuPercent ?? -1)
        }
    }
}

/// 把進程歸因到 tab 的純函式。
public enum ResourceAttribution {

    public static func build(tabs: [TabIdentity],
                             mapping: [Int: [Int32]],
                             processes: [ProcessResource],
                             previouslyMapped: Set<Int> = []) -> ResourceReport {
        var byPID: [Int32: ProcessResource] = [:]
        for process in processes {
            byPID[process.pid] = process
        }

        // 一個 pid 服務幾個 tab（攤分的分母）。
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
                // 要排在最前面，否則會被 `previouslyMapped` 判成 `stale`。
                state = .hibernated
            } else if declared.isEmpty {
                // 曾經有 pid、之後消失 = renderer 死了；從來沒有 = 握手未完成。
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

        // 在**攤分前**合計，否則 `isConsistent` 會失去意義。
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
