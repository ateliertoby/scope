// 列出某個 pid 在**螢幕上**的視窗（layer 0 = 普通應用視窗）。
//
// 為甚麼不用 AppleScript／Accessibility：那兩條路要「輔助使用」權限，在這個
// 環境會被拒（-10004），而 `System Events` 連問都問不到。`CGWindowList` 不用
// 任何權限就給 owner pid 與 bounds；視窗**標題**要螢幕錄製權限，會被遮蔽成空
// ——但我們要問的是「有冇一個真的窗」，不是它叫甚麼。
//
// 用法：
//   swift scripts/window-list.swift <pid>
// 輸出（每行一個視窗，最後一行 count=N）：
//   window layer=0 bounds={"X":556,"Y":144,"Width":1180,"Height":760}
//   count=1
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
