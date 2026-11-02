import Darwin
import Foundation

/// 量這個 app 的子進程（＝ Chromium 的 helper）。
///
/// 為什麼要自己量：CEF 不對 embedder 公開 renderer 的 OS pid（`cef_browser.h`
/// 沒有 `GetRenderProcessId`，只有 `cef_process_id_t` 那種列舉）。所以
/// 「邊個 tab 用咗幾多記憶體」這件事，官方 API 給不了 —— 這正是 SPEC §6.3
/// 說要自己搭的那一層。C3 先做最小版本：整體 helper 的數目、RSS、CPU。
///
/// 用 `proc_listchildpids` 而不是 `ps`：`ps` 在某些執行環境會回 EPERM
/// （實測見過），而且 spawn 一個子進程去量子進程本身就會干擾量測。
public enum ProcessSampler {

    public struct Child {
        public let pid: Int32
        public let path: String
        /// Activity Monitor 顯示的那個數字（`phys_footprint`），不是 `resident_size`。
        public let footprintBytes: UInt64
        /// 累計 CPU 時間（user + system），**奈秒**。
        public let cpuTime: UInt64
    }

    /// 只量一個已知的 pid。取樣器每秒用這個，不用重新掃全部進程。
    ///
    /// 回 nil 代表進程已經不在了（`proc_pid_rusage` 失敗）—— 那是「死亡」的
    /// 可靠訊號，比對進程清單便宜得多。
    public static func usage(pid: Int32) -> (footprint: UInt64, cpuTime: UInt64)? {
        let sample = rusage(pid: pid)
        guard sample.footprint > 0 || sample.cpu > 0 else { return nil }
        return (footprint: sample.footprint, cpuTime: sample.cpu)
    }

    /// 直接子進程。Chromium 的 GPU / renderer / utility 都是 browser process
    /// 的直接子進程，所以一層就夠，不需要遞歸。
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

    /// 只算 renderer。
    ///
    /// **一定要用 `bundleProcesses()`，不能用 `children()`**：實測
    /// `proc_listchildpids` 少報 —— 10 個分頁時它只回 3 個 renderer，
    /// 而 `PROC_ALL_PIDS` 看到 11 個。少報的原因是它只列「直接子進程」，
    /// 而 Chromium 的部分 helper 會被重新掛載。用錯就會得到
    /// 「10 個分頁只有 3 個 renderer」這種看似合理、實際錯的結論。
    public static func renderers() -> [Child] {
        bundleProcesses().filter { $0.path.contains("Helper (Renderer)") }
    }

    /// 只算 GPU 進程。
    ///
    /// **不可以靠 bundle 名判斷。** 實測（2026-11-02）GPU 進程是由**無後綴**的
    /// `Scope Helper.app` 起的：`--type=gpu-process`。整個
    /// `/tmp/scope-helper-launch.log` 有 324 次 GPU 啟動，全部都是這樣，
    /// `Scope Helper (GPU).app` 一次都沒有被 exec。用
    /// `path.contains("Helper (GPU)")` 會永遠回空陣列，於是「GPU 記憶體」
    /// 靜靜顯示 0 —— 又一個「0 睇落好合理」的錯答案。
    ///
    /// 正確做法是讀進程的 argv（`KERN_PROCARGS2`）看 `--type=`。
    public static func gpuProcesses() -> [Child] {
        bundleProcesses().filter { role(pid: $0.pid) == .gpu }
    }

    /// 進程在 Chromium 裡的角色。由 argv 的 `--type=` 判斷。
    public enum Role: String {
        case browser
        case renderer
        case gpu
        case network
        case storage
        case utility
        case unknown
    }

    /// 讀一個進程的 `argv`。
    ///
    /// 為什麼不用 `ps`：這個環境 `ps` 回 EPERM（實測），而且 spawn 一個進程去
    /// 量子進程本身就會干擾量測。`KERN_PROCARGS2` 是直接的 sysctl，兩次呼叫
    /// （先問大小、再取內容），成本很低。
    ///
    /// 格式（kernel 的文件沒有寫得很清楚，以下是實測出來的）：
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
        // 跳過 exec path。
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

    /// 整個 app bundle 的所有 helper，不論父子關係。
    ///
    /// 為什麼需要這個：`proc_listchildpids` 在實測中**只回 renderer**（GPU、
    /// network、storage 都不在清單裡），用它算「總記憶體」會少算一大截。
    /// 這一條改用 `PROC_ALL_PIDS` 再按可執行檔路徑過濾，拿到的是完整的
    /// 一組進程。兩者的差異本身就是有用的資訊，所以兩個都保留。
    public static func bundleProcesses() -> [Child] {
        // 一定要用**自己的** bundle 路徑做前綴。第一版只要求路徑含
        // `.app/Contents/` 且含 `Helper` —— 結果把 Google Chrome 的 helper
        // 全部數進來，總記憶體顯示 1.80 GB（其中 848MB 是別人的 renderer）。
        // 這種錯最危險：數字看起來很合理，只是不是我們的。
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

    /// app 自己（browser process）的用量。
    ///
    /// 一定要跟 helper 分開報：主進程是 Swift + AppKit + CEF 的 browser process，
    /// 它的增長意味著**我們自己的程式碼**泄漏；helper 的增長才是網頁的問題。
    /// 混在一起看，兩種原因永遠分不開。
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
        // 用一個 raw buffer 而不是 `rusage_info_v4` 變數：C 的簽名是
        // `int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer)`，
        // 而 `rusage_info_t` 本身是 `void *` —— kernel 直接把結構寫在
        // **傳進去的那個位址**上。
        //
        // 這一點我踩過：如果照 Swift 的型別提示寫成 `withUnsafeMutablePointer(to: &info)`
        // 再包一層 `rusage_info_t?`，傳進去的是「變數的位址」，kernel 就會把
        // 296 bytes 的結構寫在一個只有 8 bytes 的指標變數上 —— 蓋掉堆疊，
        // 函式回傳後 `__stack_chk_fail` 直接 abort（實測 exit 134，而 CEF 的
        // 子進程還會印一句誤導的 `No rendezvous client, terminating process
        // (parent died?)`）。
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

    /// `ri_user_time` / `ri_system_time` 是 **mach absolute time 的 tick**，
    /// 不是奈秒。這一條是實測校準出來的，不是查文件得來的：
    ///
    /// ```
    /// wall=0.500s   delta=11,965,793 ticks
    /// → 當奈秒只得 0.012s（比例 2%，不可能）
    /// → 乘 125/3 得 0.498s（比例 99.6%，吻合）
    /// ```
    ///
    /// Apple Silicon 的 timebase 是 125/3，Intel 是 1/1 —— 所以一定要讀
    /// `mach_timebase_info`，不可以寫死。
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
    ///
    /// 第一版用 `trimmingCharacters(in: " .()")` 修剪整段尾巴，遇到
    /// `.app/Contents/MacOS/…` 這種路徑就會得到 `Renderer).app/Contents/…`
    /// 這種半截字串 —— 看起來像東西，其實沒有意義。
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
