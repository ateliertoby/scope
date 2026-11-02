import AppKit
import Foundation
import CEFKit

// libproc：查子進程不需要 spawn `ps`。
//
// 這不是潔癖。在這個環境裡，app 進程有時會繼承一個限制 exec 的 seatbelt
// profile，`Process.run()` 會回 EPERM —— 那時用 `ps` 量到的「沒有子進程」
// 是假的。proc_listchildpids 是直接的 syscall，不受影響。
@_silgen_name("proc_listchildpids")
private func proc_listchildpids(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?,
                                _ bufferSize: Int32) -> Int32
@_silgen_name("proc_pidpath")
private func proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?,
                          _ bufferSize: UInt32) -> Int32

/// 報告同時寫 stdout 與檔案。
///
/// 用檔案是必要的：真正乾淨的執行方式是經 launchd（`launchctl submit`），
/// 那時 stdout 是 /dev/null，而只有離開這條被沙箱化的進程樹，CEF 才真的
/// 有權限 exec helper。
let reportPath = ProcessInfo.processInfo.environment["SCOPE_SELFTEST_REPORT"]
    ?? "/tmp/scope-selftest-report.txt"

// main.swift 的頂層變數本身就是 MainActor 隔離，不可以再加 @MainActor。
var reportLines: [String] = []

@MainActor
func emit(_ line: String) {
    print(line)
    reportLines.append(line)
    try? (reportLines.joined(separator: "\n") + "\n")
        .write(toFile: reportPath, atomically: true, encoding: .utf8)
}

/// C0 的驗收工具：不開視窗，只證明三件事。
///
///   1. framework 載得到（`LoadInMain` 找的是 `Contents/Frameworks/`）
///   2. `CefInitialize` 回 true，而且編譯期版本與執行期版本一致
///   3. helper app 起得來（即 bundle 名稱／位置／Info.plist 全部正確）
///
/// 刻意做成一支獨立執行檔而不是 `Scope --cef-selftest`：這樣 M0 的殼
/// 一行都不用改，`swift test` 也不受影響。它必須在 `Scope.app` 裡面執行，
/// 否則 `NSBundle.mainBundle` 找不到 framework，CEF 也找不到 helper。
@MainActor
func runSelfTest() {
    let env = ProcessInfo.processInfo.environment
    let settle = env["SCOPE_SELFTEST_SECONDS"].flatMap(Double.init) ?? 6.0

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let cachePath = ("~/Library/Application Support/Scope/Default" as NSString)
        .expandingTildeInPath
    try? FileManager.default.createDirectory(
        atPath: cachePath, withIntermediateDirectories: true)

    emit("== Scope C0 自我測試 ==")
    emit("時間        : \(ISO8601DateFormatter().string(from: Date()))")
    emit("pid / ppid  : \(getpid()) / \(getppid())")
    emit("bundle      : \(Bundle.main.bundlePath)")
    emit("cache       : \(cachePath)")
    emit("log         : \(ScopeEngine.logPath())")
    let probeResult = spawnProbe()
    let trustworthy = probeResult.hasPrefix("OK")
    emit("spawn 探針  : \(probeResult)")

    // 每次都由乾淨的 log 開始，否則舊的 launch failed 會被當成這次的錯。
    try? FileManager.default.removeItem(atPath: ScopeEngine.logPath())

    // 打開 helper 追蹤（CEFHelper 的 main 第一行會看這個檔），
    // 並清掉上一次的痕跡，這樣「有沒有 exec 起來」就是可觀察的事實。
    FileManager.default.createFile(atPath: "/tmp/scope-trace-helpers", contents: nil)
    try? FileManager.default.removeItem(atPath: "/tmp/scope-helper-launch.log")

    emit("")
    emit("== helper 佈局檢查 ==")
    for line in helperLayoutReport() {
        emit("  \(line)")
    }
    emit("")

    let started = Date()
    let ok = ScopeEngine.start(withCachePath: cachePath, locale: "zh-TW")
    let elapsed = Date().timeIntervalSince(started) * 1000

    emit(String(format: "CefInitialize: %@（%.0fms）", ok ? "true" : "false", elapsed))
    emit("版本        : \(ScopeEngine.versionString())")
    emit("就緒        : \(ScopeEngine.isRunning())")
    emit("等待 \(Int(settle))s 讓子進程啟動…")

    // 不用 app.run() + Timer：經 launchd 啟動（ppid=1、沒有 GUI session 關聯）時
    // NSApplication 的事件迴圈不會轉，Timer 永遠不觸發，報告就停在這一行。
    // 手動推主 run loop 一定轉得動，而 Chromium 在 macOS 的 message pump
    // 本來就掛在同一個 CFRunLoop 上，所以 CEF 照樣有在跑。
    let deadline = Date().addingTimeInterval(settle)
    while Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }

    finish(started: ok, elapsed: elapsed, trustworthy: trustworthy)
}

@MainActor
private func finish(started ok: Bool, elapsed: Double, trustworthy: Bool) {
    let children = childProcesses()

    emit("")
    emit("== 取樣時的活躍子進程（只作參考，子進程可能已被重新掛載）==")
    if children.isEmpty {
        emit("  （無）")
    }
    for child in children {
        emit("  \(child.pid)  \(child.path)")
    }

    let log = (try? String(contentsOfFile: ScopeEngine.logPath(), encoding: .utf8)) ?? ""
    let launchFailures = log.components(separatedBy: "launch failed").count - 1
    let errors = log.split(separator: "\n")
        .filter { $0.contains(":ERROR:") || $0.contains(":FATAL:") }
        .map(String.init)

    let trace = (try? String(contentsOfFile: "/tmp/scope-helper-launch.log",
                             encoding: .utf8)) ?? ""
    emit("")
    emit("== helper 啟動痕跡（CEFHelper 第一行寫入）==")
    if trace.isEmpty {
        emit("  （空：CEF 從未 exec 過 helper）")
    } else {
        for line in trace.split(separator: "\n").prefix(6) {
            emit("  \(line)")
        }
    }

    emit("")
    emit("== CEF log ==")
    emit("  行數 \(log.split(separator: "\n").count)，launch failed \(launchFailures) 次")
    for line in errors.prefix(8) {
        emit("  \(line)")
    }

    let version = ScopeEngine.versionString()
    let versionsMatch = version.contains("156.0.14") && !version.contains("framework unknown")

    let gpuLaunched = trace.contains("--type=gpu-process")
    let utilityLaunched = trace.contains("--type=utility")
    let launchedCount = trace.split(separator: "\n").count

    emit("")
    emit("== 判定 ==")
    if !trustworthy {
        emit("  環境限制 exec（spawn 探針失敗），本次結果不可信")
        emit("結果：不可信")
        exit(2)
    }
    emit("  CefInitialize        \(ok ? "PASS" : "FAIL")  \(String(format: "%.0fms", elapsed))")
    emit("  helper 有起來        \(launchedCount > 0 ? "PASS" : "FAIL")  \(launchedCount) 次啟動")
    emit("  GPU 子進程           \(gpuLaunched ? "PASS" : "FAIL")")
    emit("  utility 子進程       \(utilityLaunched ? "PASS" : "FAIL")")
    emit("  無 launch failed     \(launchFailures == 0 ? "PASS" : "FAIL")")
    emit("  版本一致             \(versionsMatch ? "PASS" : "FAIL")")

    let passed = ok && gpuLaunched && utilityLaunched && launchFailures == 0 && versionsMatch
    emit(passed ? "結果：PASS" : "結果：FAIL")

    ScopeEngine.shutdown()
    exit(passed ? 0 : 1)
}

/// 靜態檢查：CEF 會去找的四個 helper 路徑，逐個確認存在且可執行。
/// 這一步與「有沒有真的啟動」是兩件事，必須分開看。
@MainActor
private func helperLayoutReport() -> [String] {
    let frameworks = Bundle.main.bundlePath + "/Contents/Frameworks"
    let names = ["", " (GPU)", " (Renderer)", " (Alerts)"]
    var lines: [String] = []
    // CEF 拼 helper 名用的是進程名（argv[0] basename），不是 CFBundleName。
    // 這支工具叫 ScopeSelfTest，所以它會找 "ScopeSelfTest Helper*"。
    let base = ProcessInfo.processInfo.processName
    lines.append("進程名（CEF 用它拼 helper 名）：\(base)")
    for suffix in names {
        let label = "\(base) Helper\(suffix)"
        let exec = "\(frameworks)/\(label).app/Contents/MacOS/\(label)"
        let exists = FileManager.default.fileExists(atPath: exec)
        let runnable = FileManager.default.isExecutableFile(atPath: exec)
        let plist = "\(frameworks)/\(label).app/Contents/Info.plist"
        let plistExists = FileManager.default.fileExists(atPath: plist)
        lines.append("\(label.padding(toLength: 30, withPad: " ", startingAt: 0))"
                     + " exec=\(exists ? "Y" : "N") 可執行=\(runnable ? "Y" : "N")"
                     + " plist=\(plistExists ? "Y" : "N")")
    }
    // 這個 bundle 的預設建置只有 "Scope Helper*"（正式 app 用的）。
    // 若以 ScopeSelfTest 執行，CEF 會找 "ScopeSelfTest Helper*"，找不到就靜靜地
    // 起不了子進程 —— 這一條是整個 C0 最貴的一課，所以直接印出來。
    let expected = frameworks + "/\(base) Helper.app"
    if !FileManager.default.fileExists(atPath: expected) {
        lines.append("")
        lines.append("⚠️  找不到 \(base) Helper*.app：CEF 拼 helper 名用的是進程名。")
        lines.append("    改用 ./scripts/selftest.sh（會自動加上那組 helper），不要直接跑這支執行檔。")
    }
    return lines
}

private struct Child {
    let pid: Int32
    let path: String
}

/// 直接問核心自己的孩子，不 spawn 任何東西。
private func childProcesses() -> [Child] {
    let capacity = 256
    var buffer = [Int32](repeating: 0, count: capacity)
    let count = buffer.withUnsafeMutableBytes { raw in
        proc_listchildpids(getpid(), raw.baseAddress,
                           Int32(raw.count))
    }
    guard count > 0 else { return [] }

    let pidCount = Int(count) / MemoryLayout<Int32>.size
    var result: [Child] = []
    for index in 0..<min(pidCount, capacity) {
        let pid = buffer[index]
        guard pid > 0 else { continue }
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        _ = pathBuffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        let raw = pathBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let path = raw.isEmpty ? "(未知)" : String(decoding: raw, as: UTF8.self)
        result.append(Child(pid: pid, path: path))
    }
    return result
}

/// 一次 posix_spawn 的探針。它失敗代表整個環境限制 exec，
/// 之後量到的「沒有子進程」就不可以當成 helper 佈局的證據。
private func spawnProbe() -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/echo")
    process.arguments = ["probe"]
    let pipe = Pipe()
    process.standardOutput = pipe
    do {
        try process.run()
        process.waitUntilExit()
        return "OK（exit=\(process.terminationStatus)）"
    } catch {
        return "FAILED：\(error.localizedDescription) —— 環境限制 exec，本次結果不可信"
    }
}

runSelfTest()
