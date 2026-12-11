import AppKit
import Browser
import CEFContent
import Content
import Darwin

/// 休眠的可行性探針，只觀察、不改行為：關掉 browser 之後 renderer 會不會走、
/// snapshot 有沒有真的像素、`WasHidden(true)` 能不能減少 footprint。
/// 用法：`SCOPE_HIBERNATE_PROBE=snapshot|hidden|close|oopif|all`（oopif 要加 `SCOPE_HIBERNATE_OOPIF_URL`）
/// 進程死亡看 `proc_pidpath`，不看 CEF 的狀態旗標。
@MainActor
enum HibernateProbe {

    private static var controller: BrowserWindowController?
    private static var failures = 0
    private static var stage = ""

    /// 對照組，用來證明量尺有效：
    /// - `noclose`：只隱藏不關閉，「renderer 全部消失」必須紅。
    /// - `wrongexpect`：換掉期待顏色，截圖斷言必須紅。
    private static var control: String {
        ProcessInfo.processInfo.environment["SCOPE_HIBERNATE_CONTROL"] ?? ""
    }

    /// 期待顏色。四個方法都要走這個入口，對照組才會全部生效。
    private static func expected(_ rgb: (Int, Int, Int)) -> (Int, Int, Int) {
        guard control == "wrongexpect" else { return rgb }
        return (255 - rgb.0, 255 - rgb.1, 255 - rgb.2)
    }

    private static let redPage = writePage("scope-probe-red.html",
                                           background: "rgb(255,0,0)", title: "Probe Red")
    private static let bluePage = writePage("scope-probe-blue.html",
                                            background: "rgb(0,0,255)", title: "Probe Blue")

    /// 有文字、色塊、漸變的頁：純色頁太容易截圖，驗不到合成後變白紙的失敗。
    private static let richPage = writeRichPage()

    static func scheduleIfRequested() {
        guard let value = ProcessInfo.processInfo.environment["SCOPE_HIBERNATE_PROBE"] else {
            return
        }
        stage = value
        // 延遲開始，等殼層與引擎穩定。
        Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { _ in
            MainActor.assumeIsolated { start() }
        }
    }

    // MARK: - 流程

    private static func start() {
        guard let c = WindowManager.shared.primaryController else {
            print("[probe] 沒有 primary controller —— 視窗未建立，無法先驗")
            exit(2)
        }
        controller = c
        print("== C0 先驗（stage=\(stage)）==")
        switch stage {
        case "snapshot": runSnapshot()
        case "hidden": runHidden()
        case "close": runClose()
        case "oopif": runOOPIF()
        case "budget": runBudget()
        default: runAll()
        }
    }

    private static func runAll() {
        runSnapshot { runHiddenImpl { runCloseImpl { finish() } } }
    }

    private static func runSnapshot() {
        runSnapshot { finish() }
    }

    private static func runHidden() {
        runHiddenImpl { finish() }
    }

    private static func runClose() {
        runCloseImpl { finish() }
    }

    // MARK: - 問題 2：snapshot 拿不拿到像素

    /// 同一頁同一刻試四個方法：`cacheDisplay`、`CGWindowListCreateImage`、
    /// `CALayer.render(in:)`、`PrintToPDF` → bitmap。
    private static func runSnapshot(_ done: @escaping () -> Void) {
        setupTab(redPage) {
            capture("紅頁", expect: expected((255, 0, 0)))
            guard let surface = controller?.debugActiveCEFSurface else {
                print("[probe] 沒有 CEF surface，跳過藍頁對照")
                return done()
            }
            surface.load(bluePage)
            after(1.6) {
                capture("藍頁（對照）", expect: expected((0, 0, 255)))
                // 控制組：純色頁若量到很多顏色，就代表量尺壞了。
                captureRichness(label: "藍頁（控制組，應該幾乎單色）", expectContent: false)
                runPDFCheck {
                    surface.load(richPage)
                    after(1.8) {
                        captureRichness(label: "內容頁（文字＋色塊＋漸變）", expectContent: true)
                        done()
                    }
                }
            }
        }
    }

    private static func runPDFCheck(_ done: @escaping () -> Void) {
        guard let surface = controller?.debugActiveCEFSurface else { return done() }
        let path = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scope-probe.pdf").path
        surface.debugWritePDF(to: path) { ok, message in
            guard ok else {
                check(false, "PDF：PrintToPDF 成功（現在失敗：\(message ?? "nil")）")
                return done()
            }
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let bytes = (attrs?[.size] as? Int) ?? 0
            print("[probe] PDF 檔案大小 = \(bytes) bytes")
            guard let doc = CGPDFDocument(URL(fileURLWithPath: path) as CFURL),
                  let page = doc.page(at: 1) else {
                check(false, "PDF：讀得回來（CGPDFDocument 開不起來）")
                return done()
            }
            let box = page.getBoxRect(.mediaBox)
            let scale: CGFloat = 2
            let width = max(1, Int(box.width * scale))
            let height = max(1, Int(box.height * scale))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                check(false, "PDF：建得出 bitmap context")
                return done()
            }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.scaleBy(x: scale, y: scale)
            ctx.drawPDFPage(page)
            guard let image = ctx.makeImage() else {
                check(false, "PDF：畫得出 bitmap")
                return done()
            }
            // 這一刻頁面是藍色，紅頁已經被換掉。
            report(name: "PDF → bitmap（藍頁）", image: image, expect: expected((0, 0, 255)))
            done()
        }
    }

    private static func capture(_ label: String, expect: (Int, Int, Int)) {
        guard let c = controller,
              let surface = c.debugActiveCEFSurface,
              let window = c.window else {
            check(false, "\(label)：拿得到 surface 與視窗")
            return
        }
        print("── 快照：\(label)（期待 rgb\(expect)）──")

        // a. NSView.cacheDisplay
        if let view = surface.debugContentResponderView {
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                report(name: "NSView.cacheDisplay（CEF 視圖 \(Int(view.bounds.width))×\(Int(view.bounds.height)))",
                       image: rep.cgImage, expect: expect)
            } else {
                print("  [snapshot] NSView.cacheDisplay：拿不到 bitmapImageRep")
            }
        } else {
            print("  [snapshot] NSView.cacheDisplay：沒有 CEF 視圖")
        }

        // b. CGWindowListCreateImage
        if let image = windowImage(window.windowNumber) {
            report(name: "CGWindowListCreateImage（window \(window.windowNumber)）", image: image, expect: expect)
        } else {
            print("  [snapshot] CGWindowListCreateImage：回 nil（權限不足或視窗不在螢幕上）")
        }

        // c. CALayer.render
        if let view = surface.view as NSView?, let layer = view.layer, let window = view.window {
            let scale = window.backingScaleFactor
            let width = max(1, Int(view.bounds.width * scale))
            let height = max(1, Int(view.bounds.height * scale))
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: nil, width: width, height: height,
                                   bitsPerComponent: 8, bytesPerRow: width * 4,
                                   space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.scaleBy(x: scale, y: scale)
                layer.render(in: ctx)
                report(name: "CALayer.render（容器 layer，\(width)×\(height)）",
                       image: ctx.makeImage(), expect: expect)
            }
        } else {
            print("  [snapshot] CALayer.render：容器沒有 layer 或 window")
        }
    }

    /// 合成之後畫面上有沒有東西。取樣整張圖（每 4 點取一點），只看中央會落在空白處。
    private static func captureRichness(label: String, expectContent: Bool) {
        guard let c = controller,
              let surface = c.debugActiveCEFSurface,
              let window = c.window,
              let view = surface.debugContentResponderView else {
            check(false, "\(label)：拿得到 surface 與 CEF 視圖")
            return
        }
        var images: [(String, CGImage?)] = []
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            images.append(("NSView.cacheDisplay", rep.cgImage))
        }
        images.append(("CGWindowListCreateImage", windowImage(window.windowNumber)))
        // `CALayer.render(in:)` 在純色頁正確，不代表在真實頁面也正確，所以要再驗。
        if let layer = surface.view.layer {
            let scale = window.backingScaleFactor
            let width = max(1, Int(surface.view.bounds.width * scale))
            let height = max(1, Int(surface.view.bounds.height * scale))
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: nil, width: width, height: height,
                                   bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.scaleBy(x: scale, y: scale)
                layer.render(in: ctx)
                images.append(("CALayer.render", ctx.makeImage()))
            }
        }

        for (name, image) in images {
            guard let image, let raster = rasterize(image) else {
                check(false, "\(label)：\(name) 拿得到圖")
                continue
            }
            var counts: [UInt32: Int] = [:]
            var total = 0
            for y in stride(from: 0, to: raster.height, by: 4) {
                for x in stride(from: 0, to: raster.width, by: 4) {
                    let rgb = raster.pixel(x: x, y: y)
                    counts[UInt32(rgb.0 << 16 | rgb.1 << 8 | rgb.2), default: 0] += 1
                    total += 1
                }
            }
            let top = counts.values.max() ?? 0
            let share = total > 0 ? Double(top) / Double(total) : 1
            print(String(format: "  [snapshot] %@ / %@：%d 種顏色，最常見一種佔 %.1f%%（取樣 %d 點）",
                         label, name, counts.count, share * 100, total))
            // 兩個方法都量，但只斷言產品會用的視窗截圖：`cacheDisplay` 在真實頁面只得到單色圖。
            guard name == "CGWindowListCreateImage" else {
                print("  [snapshot] 注意：\(name) 只用來觀察，不作斷言")
                continue
            }
            if let png = pngBytes(image) {
                print(String(format: "  [snapshot] %@ / %@：PNG %d bytes（%.2f MB）",
                             label, name, png, Double(png) / 1048576))
            }
            if expectContent {
                check(counts.count > 50 && share < 0.9,
                      "\(label)：視窗截圖截到真正的內容（\(counts.count) 種顏色，最常見佔 \(Int(share * 100))%）")
            } else {
                // 控制組看最常見顏色的佔比：視窗截圖包含工具列與陰影，顏色種類永遠不只一種。
                check(share > 0.85,
                      "\(label)：視窗截圖幾乎單色（最常見佔 \(Int(share * 100))%）—— 量尺分得出「空白」與「有內容」")
            }
        }
    }

    // MARK: - 問題 3：WasHidden 有沒有用

    private static func runHiddenImpl(_ done: @escaping () -> Void) {
        setupTab(redPage) {
            guard let surface = controller?.debugActiveCEFSurface else { return done() }
            let pids = rendererPIDs()
            print("── WasHidden：renderer pids = \(pids) ──")
            guard !pids.isEmpty else {
                print("[probe] 找不到 renderer pid —— 這一項無法回答")
                return done()
            }
            let before = footprints(pids)
            print(String(format: "  t=0.0s（未隱藏）%@", formatFootprints(pids, before)))

            surface.debugSetHidden(true)
            print("  → 呼叫 WasHidden(true)")

            after(1.0) {
                print(String(format: "  t=1.0s（隱藏後）%@", formatFootprints(pids, footprints(pids))))
                after(4.0) {
                    print(String(format: "  t=5.0s（隱藏後）%@", formatFootprints(pids, footprints(pids))))
                    after(7.0) {
                        print(String(format: "  t=12.0s（隱藏後）%@", formatFootprints(pids, footprints(pids))))
                        surface.debugSetHidden(false)
                        print("  → 呼叫 WasHidden(false)")
                        after(5.0) {
                            let after = footprints(pids)
                            print(String(format: "  t=17.0s（恢復顯示後）%@", formatFootprints(pids, after)))
                            // footprint 有沒有降只是量測結論；這裡只鎖住「隱藏期間 renderer 仍然活著」。
                            check(pids.allSatisfy { alive($0) },
                                  "WasHidden 不會殺掉 renderer（隱藏 ≠ 關閉）")
                            let verdict = summarize(before: before, after: footprints(pids))
                            print("[probe] WasHidden 對 footprint 的影響：\(verdict)")
                            done()
                        }
                    }
                }
            }
        }
    }

    // MARK: - 問題 1：關掉 browser 之後 renderer 會不會走

    private static func runCloseImpl(_ done: @escaping () -> Void) {
        setupTab(redPage) {
            guard let surface = controller?.debugActiveCEFSurface else { return done() }
            let bid = surface.browserIdentifier
            let mapped = Observation.rendererPIDsByBrowser[bid] ?? []
            let all = rendererPIDs()
            print("── 關閉：browser id = \(bid) ──")
            print("  映射表（這個分頁）= \(mapped)")
            print("  全部 renderer = \(all)")

            let watch = mapped.isEmpty ? all : mapped
            guard !watch.isEmpty else {
                print("[probe] 找不到這個分頁的 renderer pid —— 這一項無法回答")
                return done()
            }

            let t0 = Date()
            let held = surface
            if control == "noclose" {
                // 對照組：只隱藏，不關閉，下面「全部消失」必須紅。
                print("  → 對照組 noclose：只 WasHidden(true)，不關閉")
                surface.debugSetHidden(true)
            } else {
                controller?.debugCloseAllTabs()
                print("  → closeBrowser（t=0）")
            }

            var diedAt: [pid_t: Double] = [:]
            var closedNotifiedAt: Double?
            poll(timeout: 15.0) {
                for pid in watch where diedAt[pid] == nil {
                    if !alive(pid) { diedAt[pid] = Date().timeIntervalSince(t0) }
                }
                if closedNotifiedAt == nil, held.debugDidClose {
                    closedNotifiedAt = Date().timeIntervalSince(t0)
                }
                return diedAt.count == watch.count
            } then: { allGone in
                let remaining = rendererPIDs()
                for pid in watch {
                    let when = diedAt[pid].map { String(format: "%.2f s", $0) } ?? "仍然活著"
                    print("  pid \(pid)：\(when)")
                }
                print("  OnBeforeClose（debugDidClose）= \(held.debugDidClose)"
                      + (closedNotifiedAt.map { String(format: "（%.2f s）", $0) } ?? ""))
                print("  關閉後仍然存在的 renderer pids = \(remaining)（spare 進程屬正常）")

                check(allGone, "關掉 browser 之後，那個分頁的 renderer 進程全部消失（\(watch.count) 個）")
                check(held.debugDidClose, "CEF 回報了 OnBeforeClose（引擎真的放掉了 browser）")
                // 用集合不相交而不是數量下降：CEF 會留一個 spare 進程。
                check(Set(remaining).isDisjoint(with: watch),
                      "留下的 renderer 不是剛剛那個分頁的（spare 是新進程，現在 \(remaining)）")
                if let measured = footprints(watch).first, let before = measured {
                    print(String(format: "  回收的 footprint 至少 %.1f MB（只是一部分，spare 仍在）",
                                 Double(before) / 1048576))
                }
                done()
            }
        }
    }

    // MARK: - 問題 1c：一次關掉 N 個分頁，真的省回多少

    /// 量休眠 N 個分頁到底省回多少：開 5 個真實網站，逐個關，每步量全部 renderer 的 footprint。
    /// 不可以用「單一分頁 × N」推算，因為有 spare renderer，OOPIF 的 renderer 也死得較慢。
    private static func runBudget() {
        let raw = ProcessInfo.processInfo.environment["SCOPE_HIBERNATE_SITES"]
            ?? "https://example.com,https://en.wikipedia.org/wiki/Web_browser,"
             + "https://www.python.org,https://news.ycombinator.com,https://swift.org"
        let urls = raw.split(separator: ",").compactMap {
            URL(string: String($0).trimmingCharacters(in: .whitespaces))
        }
        guard let c = controller, !urls.isEmpty else { return finish() }

        c.debugCloseAllTabs()
        for url in urls { c.openNewTab(url: url) }
        print("── 預算：開了 \(urls.count) 個分頁 ──")

        poll(timeout: 45) {
            c.debugTabs.count == urls.count && c.debugTabs.allSatisfy { !$0.isLoading }
        } then: { loaded in
            check(loaded, "預算：\(urls.count) 個分頁全部載入完成（現在 \(c.debugTabs.count) 個）")
            // 載入完成之後仍在填 cache，等它靜下來。
            after(8.0) {
                printState("關閉前（穩定）")
                closeOne(keep: 1)
            }
        }
    }

    /// 由最後一個分頁開始逐個關，直到剩下 `keep` 個；每一步量一次。
    private static func closeOne(keep: Int) {
        guard let c = controller else { return finish() }
        guard c.debugTabs.count > keep else {
            after(12.0) {
                printState("全部關閉後 12s（spare 是否放手）")
                finish()
            }
            return
        }
        let index = c.debugTabs.count - 1
        let title = c.debugTabs[index].title
        c.debugCloseTab(index: index)
        after(3.0) {
            printState("關掉「\(title.prefix(28))」之後 3s")
            closeOne(keep: keep)
        }
    }

    private static func printState(_ label: String) {
        let pids = rendererPIDs()
        let values = footprints(pids).compactMap { $0 }
        let total = Double(values.reduce(0, +)) / 1048576
        let count = controller?.debugTabs.count ?? -1
        print(String(format: "[budget] %@：分頁 %d、renderer %d 個、合計 %.1f MB（%@）",
                     label, count, pids.count, total,
                     pids.map(String.init).joined(separator: ",")))
    }

    // MARK: - 問題 1b：OOPIF

    /// 驗這個 CEF build 有沒有 OOPIF：有的話，一個分頁的全部 renderer 都要一起關。
    private static func runOOPIF() {
        guard let raw = ProcessInfo.processInfo.environment["SCOPE_HIBERNATE_OOPIF_URL"],
              let url = URL(string: raw) else {
            print("[probe] 需要 SCOPE_HIBERNATE_OOPIF_URL（例如 http://localhost:8811/top.html）")
            return finish()
        }
        setupTab(url) {
            // 子 frame 的 renderer 在導航之後才 spawn。
            after(2.0) {
                guard let surface = controller?.debugActiveCEFSurface else { return finish() }
                let bid = surface.browserIdentifier
                let mapped = Observation.rendererPIDsByBrowser[bid] ?? []
                print("── OOPIF：\(raw) ──")
                print("  映射表（這個分頁）= \(mapped)")
                print("  全部 renderer = \(rendererPIDs())")
                check(mapped.count >= 2,
                      "這個分頁有兩個以上 renderer（site isolation 生效；現在 \(mapped.count) 個）")

                let t0 = Date()
                let held = surface
                controller?.debugCloseAllTabs()
                var diedAt: [pid_t: Double] = [:]
                poll(timeout: 20.0) {
                    for pid in mapped where diedAt[pid] == nil {
                        if !alive(pid) { diedAt[pid] = Date().timeIntervalSince(t0) }
                    }
                    return diedAt.count == mapped.count
                } then: { allGone in
                    for pid in mapped {
                        print("  pid \(pid)："
                              + (diedAt[pid].map { String(format: "%.2f s", $0) } ?? "仍然活著"))
                    }
                    print("  debugDidClose = \(held.debugDidClose)")
                    check(allGone, "OOPIF：關掉 browser 之後全部 renderer（含子 frame）都消失")
                    finish()
                }
            }
        }
    }

    // MARK: - 共同步驟

    /// 關掉所有分頁，再開一個載入 `url`，等到載入完成而且 browser 已建立。
    private static func setupTab(_ url: URL, then: @escaping () -> Void) {
        guard let c = controller else { return finish() }
        c.debugCloseAllTabs()
        c.openNewTab(url: url)
        poll(timeout: 12.0) {
            guard let tab = c.debugTabs.first else { return false }
            return !tab.isLoading && tab.browserIdentifier != 0
        } then: { ok in
            check(ok, "準備：分頁載入完成（\(url.lastPathComponent)）")
            // 載入完成不等於 paint 完，等第一幀上屏。
            after(0.6) { then() }
        }
    }

    // MARK: - 像素

    /// 讀幾個取樣點。`nil` 代表畫不成 bitmap。
    private static func report(name: String, image: CGImage?, expect: (Int, Int, Int)) {
        guard let image else {
            print("  [snapshot] \(name)：沒有圖")
            return
        }
        guard let raster = rasterize(image) else {
            print("  [snapshot] \(name)：\(image.width)×\(image.height) 但畫不成 bitmap")
            return
        }
        let w = raster.width, h = raster.height
        let points: [(String, Int, Int)] = [
            ("中心", w / 2, h / 2),
            ("左上", w / 10, h / 10),
            ("右上", w * 9 / 10, h / 10),
            ("左下", w / 10, h * 9 / 10),
            ("右下", w * 9 / 10, h * 9 / 10),
        ]
        var hits = 0
        var description: [String] = []
        for (label, x, y) in points {
            let rgb = raster.pixel(x: x, y: y)
            description.append("\(label)rgb\(rgb)")
            if close(rgb, expect) { hits += 1 }
        }
        print("  [snapshot] \(name)：\(w)×\(h)  \(description.joined(separator: " "))")
        check(hits >= 3, "\(name) 讀到期待的顏色（\(hits)/\(points.count) 個取樣點 ≈ rgb\(expect)）")
    }

    private struct Raster {
        let width: Int
        let height: Int
        let data: [UInt8]

        func pixel(x: Int, y: Int) -> (Int, Int, Int) {
            let cx = min(max(x, 0), width - 1)
            let cy = min(max(y, 0), height - 1)
            let i = (cy * width + cx) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
    }

    private static func rasterize(_ image: CGImage) -> Raster? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? Raster(width: w, height: h, data: data) : nil
    }

    private static func close(_ rgb: (Int, Int, Int), _ expect: (Int, Int, Int)) -> Bool {
        abs(rgb.0 - expect.0) <= 12 && abs(rgb.1 - expect.1) <= 12 && abs(rgb.2 - expect.2) <= 12
    }

    /// 自己的窗截圖。`CGWindowListCreateImage` 已 deprecated，但 ScreenCaptureKit 要螢幕錄製權限；
    /// 用 `@_silgen_name` 繞過匯入宣告，避免 deprecation 警告。
    @_silgen_name("CGWindowListCreateImage")
    private static func cgWindowListCreateImage(_ bounds: CGRect,
                                                _ option: CGWindowListOption,
                                                _ windowID: CGWindowID,
                                                _ imageOption: CGWindowImageOption) -> Unmanaged<CGImage>?

    private static func windowImage(_ windowNumber: Int) -> CGImage? {
        cgWindowListCreateImage(.null, .optionIncludingWindow,
                                CGWindowID(windowNumber), [.boundsIgnoreFraming])?.takeRetainedValue()
    }

    // MARK: - 進程

    private static func rendererPIDs() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let bytes = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.size))
        }
        let count = Int(bytes) / MemoryLayout<pid_t>.size
        guard count > 0 else { return [] }
        return pids.prefix(count).filter { pid in
            let path = executablePath(pid)
            return path.contains("Scope Helper") && path.contains("Renderer")
        }
    }

    private static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let n = buffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        guard n > 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// `proc_pidpath` 回 0 代表進程不在；`kill(pid, 0)` 沒有權限時也會失敗，分不清。
    private static func alive(_ pid: pid_t) -> Bool {
        !executablePath(pid).isEmpty
    }

    private static func footprint(_ pid: pid_t) -> UInt64? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            proc_pid_rusage(pid, RUSAGE_INFO_V4,
                            raw.baseAddress!.assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBytes { $0.load(as: rusage_info_v4.self) }.ri_phys_footprint
    }

    private static func footprints(_ pids: [pid_t]) -> [UInt64?] {
        pids.map { footprint($0) }
    }

    private static func formatFootprints(_ pids: [pid_t], _ values: [UInt64?]) -> String {
        zip(pids, values).map { pid, value in
            // 「—」代表進程已死，不是 0 bytes。
            let mb = value.map { String(format: "%.1f MB", Double($0) / 1048576) } ?? "—"
            return " pid \(pid)=\(mb)"
        }.joined()
    }

    private static func summarize(before: [UInt64?], after: [UInt64?]) -> String {
        var total: Int64 = 0
        var known = 0
        for (a, b) in zip(before, after) {
            guard let a, let b else { continue }
            total += Int64(b) - Int64(a)
            known += 1
        }
        guard known > 0 else { return "量不到（進程已死？）" }
        let mb = Double(total) / 1048576
        return String(format: "%+.1f MB（%d 個 renderer 合計）", mb, known)
    }

    // MARK: - 小工具

    private static func check(_ ok: Bool, _ message: String) {
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS" : "結果：FAIL（\(failures) 條）")
        exit(failures == 0 ? 0 : 1)
    }

    /// `Timer` 的 block 是 `@Sendable`；它一定在 main run loop 執行，所以 unchecked 成立。
    private static func after(_ seconds: TimeInterval, _ body: @escaping () -> Void) {
        final class Box: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let box = Box(body)
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { box.body() }
        }
    }

    /// 每 50ms 檢查一次，最多 `timeout` 秒。進程死亡是非同步的，單次取樣會誤報。
    private static func poll(timeout: TimeInterval,
                             until condition: @escaping () -> Bool,
                             then done: @escaping (Bool) -> Void) {
        final class Box: @unchecked Sendable {
            let condition: () -> Bool
            let done: (Bool) -> Void
            let deadline: Date
            var timer: Timer?
            init(timeout: TimeInterval, condition: @escaping () -> Bool, done: @escaping (Bool) -> Void) {
                self.condition = condition
                self.done = done
                self.deadline = Date().addingTimeInterval(timeout)
            }
            func stop() {
                timer?.invalidate()
                timer = nil
            }
        }
        let box = Box(timeout: timeout, condition: condition, done: done)
        // `timer` 由 box 持有：`Timer` 不是 Sendable，不可以在 `@Sendable` closure 裡直接用。
        box.timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if box.condition() {
                    box.stop()
                    box.done(true)
                } else if Date() > box.deadline {
                    box.stop()
                    box.done(false)
                }
            }
        }
    }

    /// 編成 PNG 之後有幾 bytes。
    private static func pngBytes(_ image: CGImage) -> Int? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])?.count
    }

    private static func writeRichPage() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scope-probe-rich.html")
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>Probe Rich</title>
        <style>
          html,body{margin:0;height:100%;font:16px -apple-system;background:#fff}
          .band{height:120px;background:linear-gradient(90deg,#f00,#0f0,#00f)}
          .box{width:200px;height:120px;background:#123;margin:16px}
        </style>
        <body><div class="band"></div><div class="box"></div>
        <p>這一段文字存在的目的只有一個：令截圖不是一張白紙。</p>
        <p>The quick brown fox jumps over the lazy dog. 0123456789</p>
        </body>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func writePage(_ name: String, background: String, title: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let html = """
        <!DOCTYPE html><meta charset="utf-8"><title>\(title)</title>
        <style>html,body{margin:0;height:100%;background:\(background)}</style>
        <body></body>
        """
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
