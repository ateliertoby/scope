import Darwin
import Foundation

/// 量這個 app 的 Chromium helper 進程。CEF 不公開 renderer 的 OS pid，所以直接問 kernel。
/// 不用 `ps`：某些執行環境會回 EPERM，而且 spawn 子進程會干擾量測。
public enum ProcessSampler {

    public struct Child {
        public let pid: Int32
        public let path: String
        /// Activity Monitor 顯示的那個數字（`phys_footprint`），不是 `resident_size`。
        public let footprintBytes: UInt64
        /// 累計 CPU 時間（user + system），奈秒。
        public let cpuTime: UInt64
    }

    /// 只量一個已知的 pid。回 nil 代表進程已經不在了。
    public static func usage(pid: Int32) -> (footprint: UInt64, cpuTime: UInt64)? {
        let sample = rusage(pid: pid)
        guard sample.footprint > 0 || sample.cpu > 0 else { return nil }
        return (footprint: sample.footprint, cpuTime: sample.cpu)
    }

    /// 只列直接子進程，會漏掉部分 helper；完整清單用 `bundleProcesses()`。
    public static func children() -> [Child] {
        let capacity = 256
        var buffer = [Int32](repeating: 0, count: capacity)
        let count = buffer.withUnsafeMutableBytes { raw in
            proc_listchildpids(getpid(), raw.baseAddress, Int32(raw.count))
        }
        guard count > 0 else { return [] }

        let pidCount = Int(count) / MemoryLayout<Int32>.size
        var result: [Child] = []
        for index in 0..<min(pidCount, capacity) {
            let pid = buffer[index]
            guard pid > 0 else { continue }
            let (footprint, cpu) = rusage(pid: pid)
            result.append(Child(pid: pid,
                                path: executablePath(pid: pid),
                                footprintBytes: footprint,
                                cpuTime: cpu))
        }
        return result
    }

    /// 必須用 `bundleProcesses()`：`children()` 會少報 renderer。
    public static func renderers() -> [Child] {
        bundleProcesses().filter { $0.path.contains("Helper (Renderer)") }
    }

    /// 不可以靠 bundle 名判斷：GPU 進程由無後綴的 `Scope Helper.app` 啟動，要看 argv 的 `--type=`。
    public static func gpuProcesses() -> [Child] {
        bundleProcesses().filter { role(pid: $0.pid) == .gpu }
    }

    /// 由 argv 的 `--type=` 判斷。
    public enum Role: String {
        case browser
        case renderer
        case gpu
        case network
        case storage
        case utility
        case unknown
    }

    /// 經 `KERN_PROCARGS2` 讀一個進程的 `argv`。格式：
    /// `[argc:int32][exec_path\0][padding \0…][argv[0]\0][argv[1]\0]…`
    public static func arguments(pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }

        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size >= 4 else { return [] }

        var argc: Int32 = 0
        withUnsafeMutableBytes(of: &argc) { destination in
            buffer.withUnsafeBytes { source in
                destination.copyBytes(from: source.prefix(4))
            }
        }

        var index = 4
        while index < size && buffer[index] != 0 { index += 1 }
        // 跳過對齊用的 0。
        while index < size && buffer[index] == 0 { index += 1 }

        var result: [String] = []
        var current: [UInt8] = []
        while index < size && result.count < Int(argc) {
            if buffer[index] == 0 {
                result.append(String(decoding: current, as: UTF8.self))
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(buffer[index])
            }
            index += 1
        }
        return result
    }

    public static func role(pid: Int32) -> Role {
        let args = arguments(pid: pid)
        guard !args.isEmpty else { return .unknown }
        guard let typeArg = args.first(where: { $0.hasPrefix("--type=") }) else {
            return .browser
        }
        switch typeArg.dropFirst("--type=".count) {
        case "renderer": return .renderer
        case "gpu-process": return .gpu
        case "utility":
            if args.contains(where: { $0.hasPrefix("--utility-sub-type=network") }) { return .network }
            if args.contains(where: { $0.hasPrefix("--utility-sub-type=storage") }) { return .storage }
            return .utility
        default: return .utility
        }
    }

    /// 整個 app bundle 的所有 helper，不論父子關係（`PROC_ALL_PIDS` 再按可執行檔路徑過濾）。
    public static func bundleProcesses() -> [Child] {
        // 必須用自己的 bundle 路徑做前綴，否則會數到其他 Chromium 瀏覽器的 helper。
        let prefix = Bundle.main.bundlePath + "/Contents/"

        let capacity = 4096
        var buffer = [Int32](repeating: 0, count: capacity)
        let bytes = buffer.withUnsafeMutableBytes { raw in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0 else { return [] }

        let count = Int(bytes) / MemoryLayout<Int32>.size
        var result: [Child] = []
        for index in 0..<min(count, capacity) {
            let pid = buffer[index]
            guard pid > 0, pid != getpid() else { continue }
            let path = executablePath(pid: pid)
            guard path.hasPrefix(prefix) else { continue }
            let (footprint, cpu) = rusage(pid: pid)
            result.append(Child(pid: pid, path: path,
                                footprintBytes: footprint, cpuTime: cpu))
        }
        return result
    }

    public static func totalFootprint(_ children: [Child]) -> UInt64 {
        children.reduce(0) { $0 + $1.footprintBytes }
    }

    /// app 自己（browser process）的用量，與 helper 分開報。
    public static func ownFootprint() -> (footprint: UInt64, cpuTime: UInt64) {
        let sample = rusage(pid: getpid())
        return (footprint: sample.footprint, cpuTime: sample.cpu)
    }

    // MARK: - 底層

    private static func executablePath(pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        _ = buffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return bytes.isEmpty ? "(未知)" : String(decoding: bytes, as: UTF8.self)
    }

    private static func rusage(pid: Int32) -> (footprint: UInt64, cpu: UInt64) {
        // 不可以傳 `rusage_info_t?` 變數的位址：kernel 會把整個結構直接寫在傳進去的位址上，
        // 只有 8 bytes 的指標變數會被寫爆堆疊。所以用一個夠大的 raw buffer。
        var buffer = [UInt8](repeating: 0, count: 1024)
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            proc_pid_rusage(pid, RUSAGE_INFO_V4,
                            raw.baseAddress!.assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard status == 0 else { return (0, 0) }
        let info = buffer.withUnsafeBytes { $0.load(as: rusage_info_v4.self) }
        return (info.ri_phys_footprint,
                toNanoseconds(info.ri_user_time + info.ri_system_time))
    }

    /// `ri_user_time`／`ri_system_time` 是 mach absolute time 的 tick，不是奈秒。
    /// timebase 隨硬件不同（Apple Silicon 125/3、Intel 1/1），不可以寫死。
    private static func toNanoseconds(_ ticks: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        guard denom > 0 else { return ticks }
        let whole: UInt64 = ticks / denom * numer
        let remainder: UInt64 = (ticks % denom) * numer / denom
        return whole + remainder
    }

    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()
}

// MARK: - 人類可讀

public extension ProcessSampler.Child {

    var shortName: String {
        (path as NSString).lastPathComponent
    }

    /// `Helper (Renderer)` → `Renderer`；`Helper` → `default`。
    var kind: String {
        guard let helper = path.range(of: "Helper") else { return shortName }
        let rest = path[helper.upperBound...]
        let end = rest.range(of: ".app")?.lowerBound ?? rest.endIndex
        let label = rest[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " .()"))
        return label.isEmpty ? "default" : label
    }
}

public func formatBytes(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    if mb >= 1024 {
        return String(format: "%.2f GB", mb / 1024)
    }
    return String(format: "%.1f MB", mb)
}
