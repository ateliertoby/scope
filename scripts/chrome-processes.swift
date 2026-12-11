// 量其他 app 的 helper 進程，用來對照 Chrome Task Manager 的 footprint。
// 用法：
//   swift scripts/chrome-processes.swift            # 所有 Chrome helper，3 秒取樣
//   swift scripts/chrome-processes.swift 5          # 取樣 5 秒
//   swift scripts/chrome-processes.swift 3 Vivaldi  # 換 app 名關鍵字
import Darwin
import Foundation

let seconds = CommandLine.arguments.count > 1 ? (Double(CommandLine.arguments[1]) ?? 3) : 3
let keyword = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "Google Chrome"

func allPids() -> [Int32] {
    let capacity = 8192
    var buffer = [Int32](repeating: 0, count: capacity)
    let bytes = buffer.withUnsafeMutableBytes { raw in
        proc_listallpids(raw.baseAddress, Int32(raw.count))
    }
    guard bytes > 0 else { return [] }
    let count = Int(bytes) / MemoryLayout<Int32>.size
    return buffer.prefix(count).filter { $0 > 0 }
}

func executablePath(pid: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard length > 0 else { return "" }
    return String(cString: buffer)
}

/// `ri_phys_footprint` 就是 Activity Monitor 顯示的那個數字（不是 resident_size）。
func usage(pid: Int32) -> (footprint: UInt64, cpu: UInt64)? {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
        }
    }
    guard result == 0 else { return nil }
    return (info.ri_phys_footprint, info.ri_user_time &+ info.ri_system_time)
}

struct Row {
    let pid: Int32
    let path: String
    let footprint: UInt64
    var cpuPercent: Double = 0
    var cpuDelta: UInt64 = 0
}

// 只保留 helper，browser 主進程另外處理。
var rows: [Row] = []
for pid in allPids() {
    let path = executablePath(pid: pid)
    guard path.contains(keyword), path.contains("Helper") else { continue }
    guard let sample = usage(pid: pid) else { continue }
    rows.append(Row(pid: pid, path: path, footprint: sample.footprint))
}

/// 由路徑猜種類。不可以只認 `(Renderer)`：Chrome 的 helper 也會叫 `(Aperitif Renderer)`。
func kind(_ path: String) -> String {
    if path.contains("Renderer") { return "renderer" }
    if path.contains("GPU") { return "gpu" }
    if path.contains("Crashpad") { return "crashpad" }
    return "utility"
}

var cpuBefore: [Int32: UInt64] = [:]
for row in rows {
    if let sample = usage(pid: row.pid) { cpuBefore[row.pid] = sample.cpu }
}

let start = Date()
Thread.sleep(forTimeInterval: seconds)
let elapsed = Date().timeIntervalSince(start)

for index in rows.indices {
    guard let after = usage(pid: rows[index].pid), let before = cpuBefore[rows[index].pid] else { continue }
    let delta = after.cpu >= before ? after.cpu - before : 0
    rows[index].cpuDelta = delta
    // 單核百分比，與 Chrome Task Manager 同一種算法，所以不除以核數。
    rows[index].cpuPercent = elapsed > 0 ? Double(delta) / 1e9 / elapsed * 100.0 : 0
}

rows.sort { $0.footprint > $1.footprint }

/// 用 tab 分隔：中文字元寬度不一，空格對不齊。
print("關鍵字「\(keyword)」｜取樣 \(String(format: "%.1f", elapsed))s｜\(rows.count) 個 helper")
print("pid\t種類\tMB\tCPU%")
var total: UInt64 = 0
var totalCPU: Double = 0
for row in rows {
    total &+= row.footprint
    totalCPU += row.cpuPercent
    print("\(row.pid)\t\(kind(row.path))\t"
          + String(format: "%.1f", Double(row.footprint) / 1048576.0)
          + "\t" + String(format: "%.2f", row.cpuPercent))
}
print("-\t合計\t" + String(format: "%.1f", Double(total) / 1048576.0)
      + "\t" + String(format: "%.2f", totalCPU))
