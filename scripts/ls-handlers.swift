// 查系統「這個 scheme／檔案類型有誰可以開、預設是誰」。
// 用法： swift scripts/ls-handlers.swift [http ...]    # 預設查 http、https、public.html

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

// 雙擊 .html 走內容類型，不是 URL scheme。只查我們在不在候選名單，不改使用者的預設。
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
