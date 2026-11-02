import AppKit
import Foundation

/// 不需要螢幕截圖權限的客觀驗證。
///
/// 為什麼不用截圖：CEF 的內容是 IOSurface 合成，`CALayer.render` 與
/// `cacheDisplay` 很可能拍到空白 —— 那樣「看不到」與「沒有 render」
/// 就分不開。所以改成從引擎內部拿兩樣東西：
///
/// | 環境變數 | 拿到什麼 | 證明什麼 |
/// |---|---|---|
/// | `SCOPE_DUMP_TEXT=<path>` | `GetMainFrame()->GetText()` | renderer 建了 DOM |
/// | `SCOPE_DUMP_PDF=<path>` | `PrintToPDF` | layout 與 paint 都跑過 |
/// | `SCOPE_TEST_URL=<url>` | 先導航到這個網址再 dump | 真實頁面而不只是新分頁 |
/// | `SCOPE_DUMP_CEF_AFTER=<秒>` | 幾秒後開始（預設 4） | 給 renderer 時間 |
@MainActor
public enum CEFDiagnostics {

    public static func scheduleIfRequested() {
        let environment = ProcessInfo.processInfo.environment

        // `SCOPE_QUIT_AFTER=N`：N 秒後走一次正常的結束流程（`NSApp.terminate`）。
        //
        // 這一條驗的是「⌘Q 會不會 crash」：關 browser 是非同步的，順序錯了
        // （先 CefShutdown 再關、或根本沒等 OnBeforeClose）就會在退出時炸。
        // 用 AppleScript 送 quit 在這部機被權限擋掉，所以讓程式自己按。
        if let seconds = environment["SCOPE_QUIT_AFTER"].flatMap(Double.init) {
            Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
                MainActor.assumeIsolated {
                    print("[cef] 觸發正常結束流程")
                    NSApp.terminate(nil)
                }
            }
        }

        guard let delay = environment["SCOPE_DUMP_CEF_AFTER"].flatMap(Double.init) else {
            return
        }

        Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                navigateThenDump(environment, extraDelay: environment["SCOPE_TEST_URL"] == nil ? 0 : 4)
            }
        }
    }

    // MARK: - 步驟

    private static func navigateThenDump(_ environment: [String: String], extraDelay: Double) {
        if let raw = environment["SCOPE_TEST_URL"],
           let url = URL(string: raw),
           let target = CEFSurfaceRegistry.live.first {
            print("[cef] 導航到 \(url.absoluteString)")
            target.load(url)
        } else if environment["SCOPE_TEST_URL"] != nil {
            print("[cef] SCOPE_TEST_URL 無效，或沒有任何 surface")
        }

        Timer.scheduledTimer(withTimeInterval: max(extraDelay, 0.1), repeats: false) { _ in
            MainActor.assumeIsolated {
                dump(environment)
            }
        }
    }

    private static func dump(_ environment: [String: String]) {
        let surfaces = CEFSurfaceRegistry.live
        print("")
        print("== CEF 狀態 ==")
        print("framework 存在：\(CEFEngine.isFrameworkPresent)  引擎執行中：\(CEFEngine.isRunning)")
        print("surface 數量：\(surfaces.count)")
        for (index, surface) in surfaces.enumerated() {
            print("  [\(index)] \(type(of: surface))"
                  + " created=\(surface.isBrowserCreated ? "Y" : "N")"
                  + " title=\(surface.title ?? "nil")"
                  + " url=\(surface.currentURL?.absoluteString ?? "nil")"
                  + " back=\(surface.canGoBack ? "Y" : "N")")
        }

        guard let surface = surfaces.first(where: { $0.isBrowserCreated }) else {
            print("沒有任何已建立的 browser —— renderer 沒有起來")
            printReport("FAIL（browser 未建立）")
            exit(2)
        }

        surface.debugFetchText { text in
            MainActor.assumeIsolated {
                report(text: text, surface: surface, environment: environment)
            }
        }
    }

    private static func report(text: String, surface: CEFSurface, environment: [String: String]) {
        print("")
        print("== 頁面文字 ==")
        print("長度：\(text.count) 字")
        let preview = text.replacingOccurrences(of: "\n\n", with: "⏎")
            .prefix(180)
            .replacingOccurrences(of: "\n", with: "⏎")
        print("前 180 字：\(preview)")

        if let path = environment["SCOPE_DUMP_TEXT"] {
            do {
                try text.write(toFile: path, atomically: true, encoding: .utf8)
                print("已寫入文字檔：\(path)")
            } catch {
                print("寫入文字檔失敗：\(error.localizedDescription)")
            }
        }

        guard let pdfPath = environment["SCOPE_DUMP_PDF"] else {
            printReport("文字檢查完成")
            exit(0)
        }

        surface.debugWritePDF(to: pdfPath) { ok, message in
            MainActor.assumeIsolated {
                print("")
                print("== PrintToPDF ==")
                if ok {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: pdfPath)
                    let size = (attributes?[.size] as? Int) ?? 0
                    print("成功：\(pdfPath)（\(size) bytes）")
                    printReport("PASS")
                    exit(0)
                } else {
                    print("失敗：\(message ?? "未知原因")")
                    printReport("FAIL（PDF 失敗）")
                    exit(2)
                }
            }
        }
    }

    private static func printReport(_ verdict: String) {
        print("")
        print("結果：\(verdict)")
    }
}
