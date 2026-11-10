// 單次讀多個 pid 的 `ri_phys_footprint`（Activity Monitor 顯示的那個數字）。
//
// 用法：
//   swift scripts/pid-mem.swift 1234 5678
//   1234	36.5
//   5678	—
//
// 「—」代表讀不到（進程已死，或者沒有權限）—— **不印 0**。
// 0 會被讀成「這個進程不用記憶體」，而真相是「不知道」。本專案在這件事上
// 付過幾次代價（見 M2 §12、M1.5 C8 的分段計時）。
//
// 為什麼要有這支（`chrome-processes.swift` 已經能量）：
//   那一支是「掃一個 app 的全部 helper + 算 3 秒 CPU」，用來看全局；
//   這一支是「每 30 秒讀一次同一批 pid」，用來看時間序列（記憶體是否在降）。
//   後者要快（長時間迴圈裡叫幾百次），所以只做一件事。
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

// 沒有參數時由 stdin 讀 pid（一行一個），方便長迴圈用 pipe 餵。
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
