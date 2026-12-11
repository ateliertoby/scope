// 單次讀多個 pid 的 `ri_phys_footprint`（Activity Monitor 顯示的那個數字）。
// 用法： swift scripts/pid-mem.swift 1234 5678
// 「—」代表讀不到（進程已死或沒有權限），不印 0。
import Darwin
import Foundation

func footprint(of pid: Int32) -> UInt64? {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
        }
    }
    guard result == 0 else { return nil }
    return info.ri_phys_footprint
}

// 沒有參數時由 stdin 讀 pid（一行一個）。
var pids: [Int32] = CommandLine.arguments.dropFirst().compactMap { Int32($0) }
if pids.isEmpty {
    while let line = readLine() {
        if let value = Int32(line.trimmingCharacters(in: .whitespaces)) {
            pids.append(value)
        }
    }
}

for pid in pids {
    if let bytes = footprint(of: pid) {
        print(String(format: "%d\t%.1f", pid, Double(bytes) / 1048576.0))
    } else {
        print("\(pid)\t—")
    }
}
