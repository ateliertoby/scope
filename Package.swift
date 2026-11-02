// swift-tools-version: 6.0
import Foundation
import PackageDescription

// CEF 的路徑不是相對 target 的，所以用 #filePath 推算 package 根目錄。
// 副作用：這個 package 不能被當成別人的依賴（絕對路徑會被寫進 build 設定）。
// 這是刻意的取捨 —— 它是應用程式，不是 library。
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let cefRoot = "\(packageRoot)/vendor/cef"

// CEFKit 與 CEFHelper 都直接編 C++，需要 CEF 標頭與編譯標準。
// -std=c++20 不是偏好：cef_scoped_refptr.h 用 std::same_as，C++17 編不過。
let cefCxxSettings: [CXXSetting] = [
    .unsafeFlags(["-I", cefRoot, "-std=c++20", "-Wno-undefined-var-template"])
]

// 連結期完全不需要 Chromium Embedded Framework：CEF 的 C API 由
// libcef_dll/wrapper/libcef_dll_dylib.cc 在執行期用 dlsym 補上（實測
// otool -L 只有系統 framework）。所以這裡沒有 -framework "Chromium Embedded Framework"，
// 也不需要 rpath。framework 是執行時由 CefScopedLibraryLoader 載入的。
let cefLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-L", cefRoot, "-lcef_dll_wrapper",
        "-framework", "AppKit",
        "-framework", "Cocoa",
        "-framework", "IOSurface",
    ])
]

let package = Package(
    name: "Scope",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Scope", targets: ["Shell"]),
        .executable(name: "ScopeSelfTest", targets: ["ScopeSelfTest"]),
        .executable(name: "ScopeHelper", targets: ["CEFHelper"]),
    ],
    targets: [
        // 邊界靠 target 分隔，不靠目錄慣例：
        // Content <- 引擎接縫（M0 是 StubSurface，M1 之後多一個 CEFSurface）
        // Browser <- 純 tab 邏輯，可獨立測試
        // Shell   <- AppKit UI，唯一可以 import AppKit 視窗 API 的地方
        .target(name: "Content", path: "Sources/Content"),
        .target(name: "Browser", dependencies: ["Content"], path: "Sources/Browser"),

        // M1 的引擎實作。獨立於 Shell：Shell 只透過 `ContentSurface` 認識它，
        // 反過來 CEFContent 也不知道殼層存在。
        .target(
            name: "CEFContent",
            dependencies: ["Content", "CEFKit"],
            path: "Sources/CEFContent"
        ),

        .executableTarget(
            name: "Shell",
            dependencies: ["Browser", "Content", "CEFContent"],
            path: "Sources/Shell"
        ),

        // M1：唯一 import CEF C++ 標頭的地方。Swift 只看得到 include/ScopeCEF.h。
        .target(
            name: "CEFKit",
            path: "Sources/CEFKit",
            publicHeadersPath: "include",
            cxxSettings: cefCxxSettings,
            linkerSettings: cefLinkerSettings
        ),

        // CEF 的子進程啟動器。會被複製四次，偽裝成四個 helper app。
        .executableTarget(
            name: "CEFHelper",
            path: "Sources/CEFHelper",
            cxxSettings: cefCxxSettings,
            linkerSettings: cefLinkerSettings
        ),

        // C0 的驗收工具（不開視窗）。獨立 target 是為了讓 Shell 保持零 CEF 依賴。
        .executableTarget(
            name: "ScopeSelfTest",
            dependencies: ["CEFKit"],
            path: "Sources/ScopeSelfTest"
        ),

        .testTarget(
            name: "ScopeTests",
            dependencies: ["Browser", "Content", "Shell"],
            path: "Tests/ScopeTests"
        )
    ]
)
