// 列出某個 pid 在螢幕上的視窗（layer 0 = 普通應用視窗），最後一行是 count=N。
// 用法： swift scripts/window-list.swift <pid>
// 用 `CGWindowList`，不需要「輔助使用」權限。
import CoreGraphics
import Foundation

let pid = Int(CommandLine.arguments.dropFirst().first ?? "0") ?? 0
guard pid > 0 else {
    print("count=0")
    exit(2)
}

let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []

var count = 0
for window in windows {
    guard let owner = window[kCGWindowOwnerPID as String] as? Int, owner == pid else { continue }
    let layer = window[kCGWindowLayer as String] as? Int ?? -1
    let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let x = bounds["X"] as? Double ?? 0
    let y = bounds["Y"] as? Double ?? 0
    let w = bounds["Width"] as? Double ?? 0
    let h = bounds["Height"] as? Double ?? 0
    print("window layer=\(layer) frame=\(Int(x)),\(Int(y)) \(Int(w))x\(Int(h))")
    count += 1
}
print("count=\(count)")
