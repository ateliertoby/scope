// 查系統「這個 scheme／這個檔案類型有誰可以開、預設是誰」。
//
// 為甚麼不用 `lsregister -dump | grep`：那份輸出是內部格式，欄位一改就
// 靜靜地失配（grep 沒有命中會看起來像「未登記」，而實際上是格式改了）。
// LaunchServices 的 API 是穩定的介面，而且一次問得清楚。
//
// 用法： swift scripts/ls-handlers.swift [http ...]
//       不給參數就查 http、https，以及 public.html 的候選名單。

import AppKit
import CoreServices

let schemes = CommandLine.arguments.count > 1
    ? Array(CommandLine.arguments.dropFirst())
    : ["http", "https"]

for scheme in schemes {
    let handlers = LSCopyAllHandlersForURLScheme(scheme as CFString)?
        .takeRetainedValue() as? [String] ?? []
    let current = LSCopyDefaultHandlerForURLScheme(scheme as CFString)?
        .takeRetainedValue() as? String ?? "（無）"
    print("\(scheme) default=\(current)")
    print("\(scheme) handlers=\(handlers.joined(separator: ","))")
}

// 雙擊 .html 走的是內容類型，不是 URL scheme。這裡只查「我們在不在候選名單」——
// 把它設成預設是使用者的決定，測試不可以代做。
let htmlViewers = LSCopyAllRoleHandlersForContentType("public.html" as CFString,
                                                      LSRolesMask.viewer)?
    .takeRetainedValue() as? [String] ?? []
print("public.html viewers=\(htmlViewers.joined(separator: ","))")

if let defaultApp = LSCopyDefaultApplicationURLForContentType("public.html" as CFString,
                                                              LSRolesMask.viewer,
                                                              nil)?.takeRetainedValue() as URL? {
    print("public.html default=\(defaultApp.path)")
} else {
    print("public.html default=（無）")
}
