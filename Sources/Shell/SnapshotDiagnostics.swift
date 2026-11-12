import AppKit
import Foundation

/// M3 C2：快照儲存的驗收台。
///
/// 為甚麼需要它（而不是只寫單元測試）：單元測試可以驗「命名、清理、壞檔回 nil」，
/// 但驗不到**像素**——而 C0 已經證明「拿到一張圖」與「拿到真正的畫面」是兩件事
/// （`NSView.cacheDisplay` 在真實頁面上是一張白紙，卻完全沒有錯誤）。
///
/// 所以這一節的每一條像素斷言都走**完整路徑**：
/// 真實視窗截圖 → 裁切內容區 → 寫 PNG → 讀回檔案 → 解碼 → 讀像素。
/// 中間任何一步偷偷回一張空白圖，中心像素就不會是紅／藍，顏色種類也不會夠多。
///
/// 用法：
/// ```
/// SCOPE_HIB_DIR=/tmp/scope-snap SCOPE_SNAPSHOT_TEST=3 SCOPE_SNAPSHOT_QUIT=1 \
///   ./build/Scope.app/Contents/MacOS/Scope
/// ```
/// `SCOPE_HIB_DIR` 是**必要**的：這一節會寫檔、刪檔、故意做壞檔。
/// 沒有指定就不跑，而不是「跑在使用者的快照目錄裡」。
@MainActor
enum SnapshotDiagnostics {

    private static var controller: BrowserWindowController?
    private static var failures = 0
    private static var checks = 0
    private static var store: SnapshotStore?

    private static let redPage = writePage("scope-snap-red.html", body: """
        <body style="margin:0;height:100vh;background:rgb(255,0,0)"></body>
        """, title: "Snap Red")
    private static let bluePage = writePage("scope-snap-blue.html", body: """
        <body style="margin:0;height:100vh;background:rgb(0,0,255)"></body>
        """, title: "Snap Blue")
    private static let richPage = writePage("scope-snap-rich.html", body: """
        <style>
          html,body{margin:0;height:100%;font:16px -apple-system;background:#fff}
          .band{height:120px;background:linear-gradient(90deg,#f00,#0f0,#00f)}
          .box{width:220px;height:120px;background:#123;margin:16px}
        </style>
        <div class="band"></div><div class="box"></div>
        <p>這一段文字存在的目的只有一個：令截圖不是一張白紙。</p>
        <p>The quick brown fox jumps over the lazy dog. 0123456789</p>
        """, title: "Snap Rich")

    /// 滿版雜訊。用途只有一個：令 PNG **一定**超過 3MB，從而驗「降尺寸」那條路。
    /// 用 canvas 逐像素填隨機色，因為 PNG 對隨機資料幾乎沒有壓縮率。
    private static let noisePage = writePage("scope-snap-noise.html", body: """
        <body style="margin:0"><canvas id="c"></canvas>
        <script>
          const c = document.getElementById('c');
          c.width = 1180; c.height = 696;
          const ctx = c.getContext('2d');
          const img = ctx.createImageData(c.width, c.height);
          for (let i = 0; i < img.data.length; i += 4) {
            img.data[i] = Math.random() * 255;
            img.data[i+1] = Math.random() * 255;
            img.data[i+2] = Math.random() * 255;
            img.data[i+3] = 255;
          }
          ctx.putImageData(img, 0, 0);
        </script>
        """, title: "Snap Noise")

    private static var realSite: URL {
        if let raw = ProcessInfo.processInfo.environment["SCOPE_SNAPSHOT_SITE"],
           let url = URL(string: raw) {
            return url
        }
        return URL(string: "https://en.wikipedia.org/wiki/Web_browser")!
    }

    static func scheduleIfRequested() {
        guard let value = ProcessInfo.processInfo.environment["SCOPE_SNAPSHOT_TEST"],
              let delay = Double(value) else { return }
        Timer.scheduledTimer(withTimeInterval: max(0.5, delay), repeats: false) { _ in
            MainActor.assumeIsolated { start() }
        }
    }

    // MARK: - 流程

    private static func start() {
        guard let c = WindowManager.shared.primaryController else {
            print("[snap] 沒有 primary controller")
            exit(2)
        }
        controller = c

        guard ProcessInfo.processInfo.environment["SCOPE_HIB_DIR"] != nil else {
            print("[snap] 需要 SCOPE_HIB_DIR —— 這一節會寫檔與刪檔，不在使用者的目錄跑")
            exit(2)
        }
        store = c.snapshots
        print("== 快照儲存（C2）：目錄 \(c.snapshots.directory.path) ==")
        c.snapshots.removeAllForDiagnostics()

        c.debugCloseAllTabs()
        c.openNewTab(url: redPage)
        waitLoaded {
            stepColor("紅頁", page: redPage, expect: (255, 0, 0)) {
                stepColor("藍頁（對照）", page: bluePage, expect: (0, 0, 255)) {
                    stepRich {
                        stepNoise {
                            stepRealSite {
                                stepCorrupt {
                                    stepTabClose { finish() }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 一種顏色的完整往返：截圖 → 寫 PNG → 讀回 → 讀中心像素。
    private static func stepColor(_ label: String, page: URL,
                                  expect: (Int, Int, Int), then next: @escaping () -> Void) {
        guard let c = controller, let store else { return finish() }
        c.debugCloseAllTabs()
        c.openNewTab(url: page)
        waitLoaded {
            // 等合成器把新頁面畫出來（見 `waitForFrame`）。不等就會量到上一頁。
            waitForFrame(label: label, until: { image in
                guard let raster = rasterize(image) else { return false }
                return near(raster.pixel(x: raster.width / 2, y: raster.height / 2), expect)
            }) { settled in
            guard let image = settled else {
                check(false, "\(label)：拿到截圖")
                return next()
            }
            let tabID = c.debugTabs.first?.id ?? UUID()
            guard let record = store.write(image, tabID: tabID) else {
                check(false, "\(label)：寫入 snapshot")
                return next()
            }
            // 尺寸：內容區 1180×696 @2x → 2360×1392。差 2px 以內算對。
            let content = c.debugContentContainer.bounds
            let expectedW = Int(content.width * 2), expectedH = Int(content.height * 2)
            check(abs(record.width - expectedW) <= 2 && abs(record.height - expectedH) <= 2,
                  "\(label)：截圖裁到內容區（現在 \(record.width)×\(record.height)，期望 \(expectedW)×\(expectedH)）")

            guard let decoded = store.read(named: record.name), let raster = rasterize(decoded) else {
                check(false, "\(label)：讀回解碼")
                return next()
            }
            let center = raster.pixel(x: raster.width / 2, y: raster.height / 2)
            check(near(center, expect),
                  "\(label)：PNG 往返之後中心仍然是 rgb\(expect)（現在 rgb\(center)）")
            print(String(format: "  [snap] %@：PNG %d bytes（%.2f MB）%dx%d",
                         label, record.bytes, Double(record.bytes) / 1048576,
                         record.width, record.height))
            next()
            }
        }
    }

    /// 「有內容」與「空白」的分界：真實頁面顏色種類遠多於 50，且沒有任何一色
    /// 佔超過 90%。純藍頁在同一個量尺下是 1 種顏色（控制組在上一步）。
    private static func stepRich(then next: @escaping () -> Void) {
        guard let c = controller, let store else { return finish() }
        c.debugCloseAllTabs()
        c.openNewTab(url: richPage)
        waitLoaded {
            waitForFrame(label: "內容頁", until: { image in
                guard let raster = rasterize(image) else { return false }
                return richness(raster).colors > 50
            }) { settled in
            guard let image = settled, let raster = rasterize(image) else {
                check(false, "內容頁：拿到截圖")
                return next()
            }
            let stats = richness(raster)
            check(stats.colors > 50 && stats.topShare < 0.9,
                  "內容頁：截到真正的內容（\(stats.colors) 種顏色，最常見佔 \(Int(stats.topShare * 100))%）")
            if let record = store.write(image, tabID: c.debugTabs.first?.id ?? UUID()) {
                print(String(format: "  [snap] 內容頁：PNG %d bytes（%.2f MB）%dx%d",
                             record.bytes, Double(record.bytes) / 1048576,
                             record.width, record.height))
            } else {
                check(false, "內容頁：寫入 snapshot")
            }
            next()
            }
        }
    }

    /// 3MB 上限。先印「不縮的話有多大」，再印「縮完多大」——
    /// 只印後者的話，「上限沒有生效但剛好細」與「上限生效」分不開。
    private static func stepNoise(then next: @escaping () -> Void) {
        guard let c = controller, let store else { return finish() }
        c.debugCloseAllTabs()
        c.openNewTab(url: noisePage)
        waitLoaded {
            waitForFrame(label: "雜訊頁", until: { image in
                guard let raster = rasterize(image) else { return false }
                return richness(raster).colors > 50
            }) { settled in
                guard let image = settled else {
                    check(false, "雜訊頁：拿到截圖")
                    return next()
                }
                let rawBytes = SnapshotStore.pngData(image)?.count ?? 0
                print(String(format: "  [snap] 雜訊頁：原圖 %dx%d、PNG %d bytes（%.1f MB）—— 超過上限才應該縮",
                             image.width, image.height, rawBytes, Double(rawBytes) / 1048576))
                check(rawBytes > store.maxBytes,
                      "雜訊頁：原圖真的超過 3MB 上限（現在 \(rawBytes) bytes）—— 否則這一格驗不到東西")

                guard let record = store.write(image, tabID: c.debugTabs.first?.id ?? UUID()) else {
                    check(false, "雜訊頁：寫入 snapshot")
                    return next()
                }
                check(record.downscaled,
                      "雜訊頁：超過上限 → 有縮（現在 downscales=\(record.downscales)，\(record.width)×\(record.height)）")
                check(record.bytes <= store.maxBytes,
                      "雜訊頁：縮完之後 ≤ 3MB（現在 \(record.bytes) bytes）")
                check(record.width < image.width,
                      "雜訊頁：寬度真的變細（現在 \(record.width) < \(image.width)）")
                // 縮過之後仍然是「這張圖」，不是一片白：顏色種類要夠多。
                if let decoded = store.read(named: record.name), let raster = rasterize(decoded) {
                    let stats = richness(raster)
                    check(stats.colors > 50,
                          "雜訊頁：縮細之後仍然有內容（\(stats.colors) 種顏色）")
                } else {
                    check(false, "雜訊頁：縮細之後讀得回來")
                }
                next()
            }
        }
    }

    /// 真實網頁的 PNG 大小 —— 預算表 §4 那個「真實網頁 C2 量」的數字。
    private static func stepRealSite(then next: @escaping () -> Void) {
        guard let c = controller, let store else { return finish() }
        c.debugCloseAllTabs()
        c.openNewTab(url: realSite)
        waitLoaded(timeout: 30) {
            after(2.0) {
                guard let image = capture() else {
                    check(false, "真實網頁：拿到截圖")
                    return next()
                }
                guard let record = store.write(image, tabID: c.debugTabs.first?.id ?? UUID()) else {
                    check(false, "真實網頁：寫入 snapshot")
                    return next()
                }
                let stats = richness(rasterize(image) ?? Raster(width: 0, height: 0, data: []))
                print(String(format: "  [snap] 真實網頁 %@：PNG %d bytes（%.2f MB）%dx%d、%d 種顏色、downscales=%d",
                             realSite.host() ?? "?", record.bytes,
                             Double(record.bytes) / 1048576,
                             record.width, record.height, stats.colors, record.downscales))
                check(record.bytes < store.maxBytes,
                      "真實網頁：PNG 在 3MB 以內（現在 \(record.bytes) bytes）")
                next()
            }
        }
    }

    /// 壞檔與缺檔：回 nil，不 crash。這是 D2「snapshot 是 cache，不是真相」的
    /// 直接驗證 —— 沒有它，磁碟滿或斷電就會變成「開分頁即 crash」。
    private static func stepCorrupt(then next: @escaping () -> Void) {
        guard let store else { return finish() }

        check(store.read(named: "does-not-exist-\(UUID().uuidString).png") == nil,
              "不存在的檔：read 回 nil")

        // 做一個「截斷的 PNG」：真實檔案的頭 60%。
        let original = store.fileNames().first
        if let original,
           let data = try? Data(contentsOf: store.directory.appending(path: original)),
           data.count > 200 {
            let truncated = data.prefix(data.count * 6 / 10)
            let name = "truncated-\(UUID().uuidString).png"
            try? truncated.write(to: store.directory.appending(path: name))
            check(store.read(named: name) == nil,
                  "截斷的 PNG：read 回 nil，不是半張圖（\(truncated.count)/\(data.count) bytes）")
            check(SnapshotStore.looksLikeCompletePNG(truncated) == false,
                  "截斷的 PNG：完整性檢查認得出它（沒有 IEND）")
            _ = store.delete(named: name)
        } else {
            check(false, "截斷測試：找得到一個現成的 PNG 來截斷")
        }

        // 內容是垃圾但檔名正確：同樣回 nil。
        let junk = "not a png at all".data(using: .utf8)!
        let junkName = "junk-\(UUID().uuidString).png"
        try? junk.write(to: store.directory.appending(path: junkName))
        check(store.read(named: junkName) == nil, "垃圾內容：read 回 nil")
        _ = store.delete(named: junkName)

        // 刪掉真檔之後再讀：回 nil。這條與上面兩條不同 —— 它驗的是「檔案不見了」
        // 這條路（使用者清過 cache、備份軟件搬走了它）。
        if let name = store.fileNames().first {
            check(store.exists(named: name), "刪檔前：檔案存在")
            check(store.delete(named: name), "刪檔：成功")
            check(store.read(named: name) == nil, "刪檔之後：read 回 nil")
        } else {
            check(false, "刪檔測試：目錄裡有檔案")
        }
        next()
    }

    /// 分頁關閉 → 它自己的快照檔要消失，**別人的不可以**。
    ///
    /// 這條刻意同時檢查「別人的還在」：只斷言「檔案不見了」的話，
    /// 一個 `removeAll()` 的實作也會 PASS，而它會把其他分頁的快照一起清掉
    /// （使用者回到那個分頁就變成空白）。
    private static func stepTabClose(then next: @escaping () -> Void) {
        guard let c = controller, let store else { return finish() }
        store.removeAllForDiagnostics()
        c.debugCloseAllTabs()
        c.openNewTab(url: redPage)
        waitLoaded {
            guard let first = c.debugTabs.first?.id else {
                check(false, "關分頁：有分頁")
                return next()
            }
            guard let image = capture() else {
                check(false, "關分頁：拿到截圖")
                return next()
            }
            guard let keepRecord = store.write(image, tabID: first) else {
                check(false, "關分頁：寫入第一個分頁的快照")
                return next()
            }
            // 第二個分頁（要留下來的）也要有一個檔。
            c.openNewTab(url: bluePage)
            waitLoaded {
                guard let second = c.debugTabs.last?.id, second != first,
                      let image2 = capture(),
                      let otherRecord = store.write(image2, tabID: second) else {
                    check(false, "關分頁：寫入第二個分頁的快照")
                    return next()
                }
                check(store.exists(named: keepRecord.name) && store.exists(named: otherRecord.name),
                      "關分頁：兩個分頁各有快照（現在 \(store.fileCount) 個檔）")

                // 關掉第一個（非 active 的那一個）。
                c.debugCloseTab(index: 0)
                check(store.exists(named: keepRecord.name) == false,
                      "關分頁：被關那個的快照已刪（\(keepRecord.name)）")
                check(store.exists(named: otherRecord.name),
                      "關分頁：另一個分頁的快照沒有被誤刪")
                next()
            }
        }
    }

    // MARK: - 小工具

    private struct Raster {
        let width: Int
        let height: Int
        let data: [UInt8]

        func pixel(x: Int, y: Int) -> (Int, Int, Int) {
            guard width > 0, height > 0 else { return (0, 0, 0) }
            let cx = min(max(x, 0), width - 1)
            let cy = min(max(y, 0), height - 1)
            let i = (cy * width + cx) * 4
            guard i + 2 < data.count else { return (0, 0, 0) }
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

    /// 顏色種類與最常見一色的佔比（整張圖，每 4 點取一點）。
    private static func richness(_ raster: Raster) -> (colors: Int, topShare: Double) {
        guard raster.width > 0, raster.height > 0 else { return (0, 1) }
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
        return (counts.count, total > 0 ? Double(top) / Double(total) : 1)
    }

    private static func near(_ rgb: (Int, Int, Int), _ expect: (Int, Int, Int)) -> Bool {
        abs(rgb.0 - expect.0) <= 12 && abs(rgb.1 - expect.1) <= 12 && abs(rgb.2 - expect.2) <= 12
    }

    /// 等「新頁面的第一幀」。
    ///
    /// 為甚麼要等：`didFinishLoad` 只代表**主 frame 的資料載入完成**，不代表
    /// 合成器已經把新頁面呈現在 window server 的表面上。實測藍頁在載入完成
    /// 那一刻截圖會讀到 `rgb(17,17,33)`（上一頁與一層暗色仍在合成中），
    /// 而 0.1–0.5 秒之後才是純藍。
    ///
    /// 這是量測的等待，不是產品的等待：產品在**休眠那一刻**截圖，那時頁面
    /// 已經停了 15 分鐘。但如果這裡不等，斷言量到的就是「載入中的樣子」。
    /// 每次截圖都印出花了多久 —— 「第一幀要 0.4 秒」是這一節的產出之一。
    private static func waitForFrame(label: String, timeout: TimeInterval = 3.0,
                                     until predicate: @escaping (CGImage) -> Bool,
                                     then done: @escaping (CGImage?) -> Void) {
        let start = Date()
        // 把「判定合格的那一張」留住，不再截第二次：兩次截圖之間畫面可能又變了，
        // 而「用 A 判斷合格、再拿 B 去斷言」正是最難查的一種不一致。
        final class Box: @unchecked Sendable { var candidate: CGImage? }
        let box = Box()
        poll(timeout: timeout, until: {
            guard let image = capture() else { return false }
            guard predicate(image) else { return false }
            box.candidate = image
            return true
        }, then: { ok in
            let elapsed = Date().timeIntervalSince(start)
            if ok, let image = box.candidate {
                print(String(format: "  [snap] %@：載入完成後 %.2f 秒才拿到正確的一幀", label, elapsed))
                done(image)
            } else {
                print(String(format: "  [snap] %@：%.2f 秒內都沒有拿到正確的一幀", label, elapsed))
                done(nil)
            }
        })
    }

    private static func capture() -> CGImage? {
        guard let c = controller, let window = c.window else { return nil }
        return SnapshotCapture.capture(window: window, content: c.debugContentContainer)
    }

    private static func waitLoaded(timeout: TimeInterval = 15, then next: @escaping () -> Void) {
        let start = Date()
        poll(timeout: timeout, until: {
            guard let c = controller else { return false }
            return c.debugTabs.isEmpty == false && c.debugTabs.allSatisfy { !$0.isLoading }
        }, then: { ok in
            if !ok {
                check(false, "頁面在 \(Int(timeout)) 秒內載入完成（現在 \(controller?.debugTabs.map(\.title) ?? [])）")
            }
            _ = start
            next()
        })
    }

    private static func check(_ ok: Bool, _ message: String) {
        checks += 1
        print(ok ? "PASS  \(message)" : "FAIL  \(message)")
        if !ok { failures += 1 }
    }

    private static func finish() {
        print(failures == 0 ? "結果：PASS（\(checks) 條）" : "結果：FAIL（\(failures)/\(checks) 條）")
        if ProcessInfo.processInfo.environment["SCOPE_SNAPSHOT_QUIT"] != nil {
            exit(failures == 0 ? 0 : 1)
        }
        failures = 0
    }

    private static func poll(timeout: TimeInterval, until condition: @escaping () -> Bool,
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
            func stop() { timer?.invalidate(); timer = nil }
        }
        let box = Box(timeout: timeout, condition: condition, done: done)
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

    /// `Timer` 的 block 是 `@Sendable`；closure 捕捉 main-actor 的東西，
    /// 包一層 unchecked 盒子（與 C6 的 DragDiagnostics 同一個做法）。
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

    private static func writePage(_ name: String, body: String, title: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let html = "<!DOCTYPE html><meta charset=\"utf-8\"><title>\(title)</title>\(body)"
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
