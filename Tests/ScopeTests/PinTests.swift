import CoreGraphics
import Foundation
import JavaScriptCore
import Testing

@testable import Browser
@testable import Shell

/// M4 M3：瀏覽器原生「指／框」批註。
@Suite("M4 M3 Pins")
struct PinTests {

    // MARK: - 夾具

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-pin-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// 固定時鐘：TASK.md 與時間戳可以逐字比對。
    private func makeStore(root: URL? = nil, projects: URL? = nil) -> PinStore {
        PinStore(root: root ?? tempDirectory(), projectsConfigURL: projects,
                 now: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])

    private func elementDraft(text: String = "呢個按鈕太細",
                              url: String = "http://localhost:5273/orders",
                              withSource: Bool = true) -> PinDraft {
        PinDraft(kind: .element, text: text, url: url, page: "/orders", viewport: "1280×800",
                 viewportW: 1280, viewportH: 800,
                 file: withSource ? "src/components/OrdersPanel.jsx" : nil,
                 line: withSource ? 44 : nil, col: withSource ? 17 : nil,
                 comp: withSource ? "OrdersPanel" : nil,
                 occ: withSource ? 1 : nil, total: withSource ? 4 : nil,
                 rowText: "WG1071 · Hoi Cheung Ltd · $12,900 · 待付款",
                 selector: "tbody > tr:nth-of-type(2) > td > span.badge",
                 box: PinRect(x: 948, y: 359, w: 51, h: 22),
                 styles: "display:inline-block; color:rgb(0, 0, 0)")
    }

    private func regionDraft(url: String = "https://example.com/stats") -> PinDraft {
        PinDraft(kind: .region, text: "呢兩張卡之間空隙太大", url: url, page: "/stats",
                 viewportW: 1440, viewportH: 900,
                 styles: "display:grid; gap:12px",
                 anchor: PinAnchor(selector: "main > section.stats", tag: "section"),
                 inside: [PinInsideItem(comp: "div.card", selector: "section.stats > div.card", n: 2)],
                 rel: PinRect(x: 0.05, y: 0.13, w: 0.51, h: 0.76),
                 area: PinRect(x: 300, y: 92, w: 600, h: 84))
    }

    // MARK: - PinStore：建立

    @Test("建立 element pin（有 data-src）：欄位、截圖、TASK.md")
    func createElementWithSource() throws {
        let store = makeStore()
        let pin = try store.create(draft: elementDraft(), screenshotPNG: Self.png)

        #expect(pin.id == "p001")
        #expect(pin.status == .open)
        #expect(pin.kind == .element)
        #expect(pin.origin == "http://localhost:5273")
        #expect(pin.file == "src/components/OrdersPanel.jsx")
        #expect(pin.line == 44 && pin.col == 17 && pin.occ == 1 && pin.total == 4)
        #expect(pin.box == PinRect(x: 948, y: 359, w: 51, h: 22))
        #expect(pin.shot == "shots/p001.png")
        #expect(pin.createdAt == "2027-01-15T08:00:00.000Z")

        let shot = store.root.appendingPathComponent("shots/p001.png")
        #expect(try Data(contentsOf: shot) == Self.png)

        let task = try String(contentsOf: store.root.appendingPathComponent("TASK.md"), encoding: .utf8)
        #expect(task.contains("## 待處理（1）"))
        #expect(task.contains("### p001 · open"))
        #expect(task.contains("- 位置：`src/components/OrdersPanel.jsx:44:17` （元件 OrdersPanel）"))
        #expect(task.contains("第 2 / 4 個"))
        #expect(task.contains("`shots/p001.png`"))
    }

    @Test("建立 element pin（外部網站，沒有 data-src）：不要求 file，用 selector 定位")
    func createElementWithoutSource() throws {
        let store = makeStore()
        let pin = try store.create(draft: elementDraft(url: "https://news.ycombinator.com/item?id=1#c2",
                                                       withSource: false),
                                   screenshotPNG: nil)
        #expect(pin.file == nil && pin.line == nil && pin.total == nil)
        #expect(pin.selector == "tbody > tr:nth-of-type(2) > td > span.badge")
        #expect(pin.origin == "https://news.ycombinator.com")
        #expect(pin.shot == nil)

        let task = store.renderTaskMarkdown(store.list())
        #expect(task.contains("外部網頁，冇 `data-src`"))
        #expect(task.contains("- 選擇器：`tbody > tr:nth-of-type(2) > td > span.badge`"))
        #expect(task.contains("- 頁面：https://news.ycombinator.com/item?id=1#c2"))
        #expect(!task.contains("nil"))
    }

    @Test("建立 region pin：anchor／inside／rel／area")
    func createRegion() throws {
        let store = makeStore()
        let pin = try store.create(draft: regionDraft(), screenshotPNG: Self.png)
        #expect(pin.kind == .region)
        #expect(pin.anchor?.selector == "main > section.stats")
        #expect(pin.inside?.first?.n == 2)
        #expect(pin.area == PinRect(x: 300, y: 92, w: 600, h: 84))
        #expect(pin.box == nil && pin.file == nil)
        #expect(pin.viewport == "1440×900")

        let task = store.renderTaskMarkdown([pin])
        #expect(task.contains("### p001 · open · 範圍"))
        #expect(task.contains("- 相對位置：左 5% · 上 13% · 闊 51% · 高 76%"))
        #expect(task.contains("- 實際大小：600×84 CSS px"))
        #expect(task.contains("1. div.card `section.stats > div.card` ×2"))
    }

    @Test("ID 連號、JSONL 一行一條、重新開 store 讀得回來")
    func sequentialIDsAndReload() throws {
        let root = tempDirectory()
        let store = makeStore(root: root)
        for index in 1...3 {
            let pin = try store.create(draft: elementDraft(text: "第 \(index) 條"), screenshotPNG: nil)
            #expect(pin.id == String(format: "p%03d", index))
        }
        let lines = try String(contentsOf: root.appendingPathComponent("pins.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        #expect(lines.count == 3)

        let reopened = makeStore(root: root)
        #expect(reopened.list().map(\.id) == ["p001", "p002", "p003"])
        #expect(reopened.list().map(\.text) == ["第 1 條", "第 2 條", "第 3 條"])
        #expect(try reopened.create(draft: elementDraft(), screenshotPNG: nil).id == "p004")
    }

    @Test("草稿：text 必填，2000 字上限；壞 JSON／空白 text 拒絕")
    func draftValidation() throws {
        #expect(throws: PinDraft.DecodeError.emptyText) {
            try PinDraft.decode(#"{"type":"create","text":"   ","url":"https://a.test/"}"#)
        }
        #expect(throws: PinDraft.DecodeError.malformed) { try PinDraft.decode("not json") }
        #expect(throws: PinDraft.DecodeError.malformed) { try PinDraft.decode(#"{"url":"x"}"#) }

        let draft = try PinDraft.decode(#"{"type":"create","kind":"element","text":"ok","selector":"a"}"#)
        #expect(draft.text == "ok" && draft.file == nil)

        let store = makeStore()
        let long = try store.create(draft: elementDraft(text: String(repeating: "字", count: 2500)),
                                    screenshotPNG: nil)
        #expect(long.text.count == 2000)
    }

    @Test("寬鬆讀取：ui-pin-vite 寫的舊 pin（沒有 url／origin，帶 raw／elText）")
    func readsLegacyVitePins() throws {
        let root = tempDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = #"{"id":"p001","status":"open","kind":"element","text":"太細","viewport":"1280×800","page":"/","createdAt":"2026-01-01T00:00:00.000Z","raw":"src/A.jsx:4:2","occ":0,"file":"src/A.jsx","line":4,"col":2,"comp":"A","total":1,"elText":"OK","rowText":"","selector":"button","box":{"x":1,"y":2,"w":3,"h":4}}"#
        try (legacy + "\nnot json\n").write(to: root.appendingPathComponent("pins.jsonl"),
                                            atomically: true, encoding: .utf8)
        let store = makeStore(root: root)
        let pins = store.list()
        #expect(pins.count == 1)
        #expect(pins.first?.url == "" && pins.first?.file == "src/A.jsx")

        // 改狀態之後，我們不認識的欄位（raw、elText）原樣保留。
        _ = try store.update(id: "p001", status: .done, note: "改咗")
        let text = try String(contentsOf: root.appendingPathComponent("pins.jsonl"), encoding: .utf8)
        #expect(text.contains(#""raw":"src/A.jsx:4:2""#))
        #expect(text.contains(#""elText":"OK""#))
        #expect(text.contains("not json"))
        #expect(try store.create(draft: elementDraft(), screenshotPNG: nil).id == "p002")
    }

    // MARK: - PinStore：更新與查詢

    @Test("update：改 status／note／updatedAt；不存在回 nil；ID 格式不對丟錯；從不刪 pin")
    func updatePins() throws {
        let store = makeStore()
        try store.create(draft: elementDraft(), screenshotPNG: nil)
        try store.create(draft: regionDraft(), screenshotPNG: nil)

        let updated = try #require(try store.update(id: "p002", status: .done, note: "gap 改 24px"))
        #expect(updated.status == .done && updated.note == "gap 改 24px")
        #expect(updated.updatedAt == "2027-01-15T08:00:00.000Z")
        #expect(updated.kind == .region)

        let noteOnly = try #require(try store.update(id: "p001", status: nil, note: "睇緊"))
        #expect(noteOnly.status == .open && noteOnly.note == "睇緊")

        #expect(try store.update(id: "p999", status: .done, note: nil) == nil)
        #expect(throws: PinStoreError.invalidID("../x")) {
            try store.update(id: "../x", status: .done, note: nil)
        }
        #expect(store.list().count == 2)

        let task = store.renderTaskMarkdown(store.list())
        #expect(task.contains("## 待處理（1）"))
        #expect(task.contains("## 已完成（1）"))
        #expect(task.contains("- p002 · `main > section.stats` · 呢兩張卡之間空隙太大 → gap 改 24px"))
    }

    @Test("list(status:url:)：狀態過濾、網址前綴（忽略 #fragment）、順序穩定")
    func listFilters() throws {
        let store = makeStore()
        try store.create(draft: elementDraft(url: "http://localhost:5273/orders#top"), screenshotPNG: nil)
        try store.create(draft: regionDraft(url: "https://example.com/stats"), screenshotPNG: nil)
        try store.create(draft: elementDraft(url: "http://localhost:5273/settings"), screenshotPNG: nil)
        _ = try store.update(id: "p003", status: .wontfix, note: nil)

        #expect(store.list().map(\.id) == ["p001", "p002", "p003"])
        #expect(store.list(status: .open).map(\.id) == ["p001", "p002"])
        #expect(store.list(status: .wontfix).map(\.id) == ["p003"])
        #expect(store.list(url: "http://localhost:5273").map(\.id) == ["p001", "p003"])
        #expect(store.list(url: "http://localhost:5273/orders#other").map(\.id) == ["p001"])
        #expect(store.list(status: .open, url: "https://example.com/").map(\.id) == ["p002"])
    }

    @Test("screenshotData：讀得到；ID 格式不對（../）、不存在、symlink 一律 nil")
    func screenshotLookup() throws {
        let store = makeStore()
        try store.create(draft: elementDraft(), screenshotPNG: Self.png)
        #expect(store.screenshotData(for: "p001") == Self.png)
        #expect(store.screenshotData(for: "p002") == nil)
        for bad in ["../p001", "p001/../../etc/passwd", "p1", "P001", "p001.png", "", "p00a", "p0001x"] {
            #expect(store.screenshotData(for: bad) == nil, "\(bad)")
        }

        // symlink 不跟隨。
        let secret = tempDirectory()
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        let target = secret.appendingPathComponent("secret.png")
        try Data("secret".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: store.root.appendingPathComponent("shots/p005.png"), withDestinationURL: target)
        #expect(store.screenshotData(for: "p005") == nil)
    }

    @Test("ID 格式")
    func idFormat() {
        #expect(PinStore.isValidID("p001"))
        #expect(PinStore.isValidID("p1234"))
        #expect(!PinStore.isValidID("p01"))
        #expect(!PinStore.isValidID("x001"))
        #expect(!PinStore.isValidID("p-01"))
        #expect(!PinStore.isValidID("p001 "))
        #expect(PinStore.formatID(7) == "p007")
        #expect(PinStore.formatID(1234) == "p1234")
    }

    @Test("origin → 專案映射：寫進 <專案>/.ui/；ID 跨位置唯一；PATCH 找得到")
    func projectMapping() throws {
        let root = tempDirectory()
        let project = tempDirectory()
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let config = tempDirectory().appendingPathComponent("pin-projects.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let mapping = ["http://localhost:5273/": project.path,
                       "http://missing.test": "/definitely/not/here",
                       "not a url": project.path]
        try JSONSerialization.data(withJSONObject: mapping).write(to: config)

        let store = makeStore(root: root, projects: config)
        #expect(store.projectMap().keys.sorted() == ["http://localhost:5273"])

        let external = try store.create(draft: regionDraft(), screenshotPNG: nil)
        let local = try store.create(draft: elementDraft(), screenshotPNG: Self.png)
        #expect(external.id == "p001" && local.id == "p002")
        #expect(local.shot == ".ui/shots/p002.png")

        let ui = project.appendingPathComponent(".ui")
        #expect(FileManager.default.fileExists(atPath: ui.appendingPathComponent("pins.jsonl").path))
        #expect(FileManager.default.fileExists(atPath: ui.appendingPathComponent("TASK.md").path))
        #expect(try Data(contentsOf: ui.appendingPathComponent("shots/p002.png")) == Self.png)
        // 預設位置只有外部那條。
        let defaultLines = try String(contentsOf: root.appendingPathComponent("pins.jsonl"), encoding: .utf8)
        #expect(defaultLines.contains("\"p001\"") && !defaultLines.contains("\"p002\""))

        #expect(store.list().map(\.id) == ["p001", "p002"])
        #expect(store.screenshotData(for: "p002") == Self.png)
        let done = try #require(try store.update(id: "p002", status: .done, note: "ok"))
        #expect(done.status == .done)
        let task = try String(contentsOf: ui.appendingPathComponent("TASK.md"), encoding: .utf8)
        #expect(task.contains("## 已完成（1）"))
    }

    @Test("TASK.md：頁面給的換行不能偽造 Markdown 標題")
    func taskMarkdownEscapesNewlines() throws {
        let store = makeStore()
        let pin = try store.create(draft: elementDraft(text: "第一行\n### p999 · open\n- 假"), screenshotPNG: nil)
        let task = store.renderTaskMarkdown([pin])
        #expect(!task.contains("\n### p999"))
        #expect(task.contains("- 要求：第一行 ### p999 · open - 假"))
    }

    // MARK: - SnapshotCapture.cropRect

    @Test("cropRect：Retina 2x + 24px 邊距")
    func cropRetina() {
        let rect = SnapshotCapture.cropRect(cssRect: CGRect(x: 100, y: 50, width: 40, height: 20),
                                            viewportSize: CGSize(width: 1000, height: 800),
                                            imageSize: CGSize(width: 2000, height: 1600))
        #expect(rect == CGRect(x: 152, y: 52, width: 176, height: 136))
    }

    @Test("cropRect：padding 0 就是原 rect × 倍率；非整數倍率取外接整數框")
    func cropNoPadding() {
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: 10, y: 10, width: 10, height: 10),
                                         viewportSize: CGSize(width: 100, height: 100),
                                         imageSize: CGSize(width: 200, height: 200),
                                         padding: 0) == CGRect(x: 20, y: 20, width: 20, height: 20))
        // 頁面縮放 125%：CSS px 與像素不是 2 倍。
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: 1, y: 1, width: 3, height: 3),
                                         viewportSize: CGSize(width: 800, height: 600),
                                         imageSize: CGSize(width: 2000, height: 1500),
                                         padding: 0) == CGRect(x: 2, y: 2, width: 8, height: 8))
    }

    @Test("cropRect：貼邊或超出視窗時夾在圖內")
    func cropClamps() {
        let topLeft = SnapshotCapture.cropRect(cssRect: CGRect(x: 0, y: 0, width: 50, height: 50),
                                               viewportSize: CGSize(width: 100, height: 100),
                                               imageSize: CGSize(width: 200, height: 200))
        #expect(topLeft == CGRect(x: 0, y: 0, width: 148, height: 148))

        let overflow = SnapshotCapture.cropRect(cssRect: CGRect(x: 80, y: 90, width: 100, height: 100),
                                                viewportSize: CGSize(width: 100, height: 100),
                                                imageSize: CGSize(width: 200, height: 200))
        #expect(overflow == CGRect(x: 112, y: 132, width: 88, height: 68))
    }

    @Test("cropRect：不合理輸入回 nil")
    func cropInvalid() {
        let image = CGSize(width: 200, height: 200)
        let viewport = CGSize(width: 100, height: 100)
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                                         viewportSize: .zero, imageSize: image) == nil)
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: 0, y: 0, width: 0, height: 10),
                                         viewportSize: viewport, imageSize: image) == nil)
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
                                         viewportSize: viewport, imageSize: image) == nil)
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                                         viewportSize: viewport, imageSize: .zero) == nil)
        // 完全在畫面外（加了邊距也碰不到）。
        #expect(SnapshotCapture.cropRect(cssRect: CGRect(x: 500, y: 500, width: 10, height: 10),
                                         viewportSize: viewport, imageSize: image) == nil)
    }

    // MARK: - Bridge：PATCH /pins

    static let token = String(repeating: "cd", count: 32)
    static let port: UInt16 = 19222

    private func patchRequest(path: String = "/pins/p001", body: String = #"{"status":"done","note":"ok"}"#,
                              extraHeaders: String = "") -> String {
        "PATCH \(path) HTTP/1.1\r\nHost: 127.0.0.1:19222\r\nAuthorization: Bearer \(Self.token)\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\(extraHeaders)\r\n\(body)"
    }

    private func parsed(_ raw: String) -> BridgeRequest? {
        if case .complete(let request) = BridgeHTTPParser.parse(Data(raw.utf8)) { return request }
        return nil
    }

    private func failureStatus(_ raw: String) -> Int? {
        if case .failure(let response) = BridgeHTTPParser.parse(Data(raw.utf8)) { return response.status }
        return nil
    }

    @Test("PATCH /pins/p001：body 完整 → complete，通過安全閘，路由 patchPin，body 解析")
    func patchParses() throws {
        let request = try #require(parsed(patchRequest()))
        #expect(request.method == "PATCH" && request.path == "/pins/p001")
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"status":"done","note":"ok"}"#)
        #expect(BridgeSecurity.validate(request: request, expectedToken: Self.token, port: Self.port) == nil)
        #expect(BridgeRoute(method: "PATCH", path: "/pins/p001") == .patchPin("p001"))
        let patch = try BridgePinPatch.parse(request.body)
        #expect(patch == BridgePinPatch(status: .done, note: "ok"))
    }

    @Test("PATCH 分段到達：先 incomplete，收齊才 complete；多出來的 bytes → 400")
    func patchSplitPackets() {
        let full = patchRequest()
        let data = Data(full.utf8)
        let headerOnly = data.prefix(data.count - 10)
        #expect(BridgeHTTPParser.parse(headerOnly) == .incomplete)
        #expect(BridgeHTTPParser.parse(data.prefix(40)) == .incomplete)
        guard case .complete = BridgeHTTPParser.parse(data) else {
            Issue.record("expected complete")
            return
        }
        #expect(failureStatus(full + "GET /tabs HTTP/1.1\r\n\r\n") == 400)
    }

    @Test("PATCH：缺／壞 Content-Length → 400；超過 16KB → 413；Transfer-Encoding → 400")
    func patchLengthRules() {
        let base = "PATCH /pins/p001 HTTP/1.1\r\nHost: 127.0.0.1:19222\r\n"
        #expect(failureStatus(base + "\r\n{}") == 400)
        #expect(failureStatus(base + "Content-Length: -1\r\n\r\n") == 400)
        #expect(failureStatus(base + "Content-Length: +2\r\n\r\n{}") == 400)
        #expect(failureStatus(base + "Content-Length: abc\r\n\r\n") == 400)
        #expect(failureStatus(base + "Content-Length: 20000\r\n\r\n") == 413)
        #expect(failureStatus(base + "Transfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n{}") == 400)
        #expect(failureStatus(base + "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}") == 400)
        let huge = String(repeating: "x", count: BridgeHTTPParser.maxRequestSize)
        #expect(failureStatus(patchRequest(body: huge)) == 413)
    }

    @Test("GET 帶 body 仍然 400；Transfer-Encoding 400")
    func getBodyRejected() {
        let get = "GET /pins HTTP/1.1\r\nHost: 127.0.0.1:19222\r\n"
        #expect(failureStatus(get + "Content-Length: 2\r\n\r\n{}") == 400)
        #expect(failureStatus(get + "\r\n{}") == 400)
        #expect(failureStatus(get + "Transfer-Encoding: chunked\r\n\r\n") == 400)
        #expect(parsed(get + "Content-Length: 0\r\n\r\n")?.body.isEmpty == true)
    }

    @Test("安全閘：PATCH 只在 /pins/:id；Origin／壞 Host → 403；沒有 token → 401（都在方法檢查之前）")
    func patchSecurity() throws {
        func validate(_ raw: String) -> Int? {
            guard let request = parsed(raw) else { return -1 }
            return BridgeSecurity.validate(request: request, expectedToken: Self.token, port: Self.port)?.status
        }
        #expect(validate(patchRequest(path: "/active")) == 405)
        #expect(validate(patchRequest(path: "/pins")) == 405)
        #expect(validate(patchRequest(path: "/pins/p001/shot")) == 405)
        #expect(validate(patchRequest(path: "/pins/..%2Fx")) == 405)
        #expect(validate(patchRequest(path: "/pins/p01")) == 405)
        #expect(validate(patchRequest(extraHeaders: "Origin: \r\n")) == 403)
        #expect(validate(patchRequest(extraHeaders: "Origin: https://evil.test\r\n")) == 403)
        #expect(validate(patchRequest().replacingOccurrences(of: "Host: 127.0.0.1:19222",
                                                             with: "Host: evil.test")) == 403)
        let noToken = patchRequest().replacingOccurrences(of: "Authorization: Bearer \(Self.token)\r\n", with: "")
        #expect(validate(noToken) == 401)
        let wrongToken = patchRequest().replacingOccurrences(of: Self.token, with: String(repeating: "ab", count: 32))
        #expect(validate(wrongToken) == 401)
        // 未驗證的 PATCH 去錯誤路徑：仍然先 401，不透露方法表。
        #expect(validate(noToken.replacingOccurrences(of: "/pins/p001", with: "/active")) == 401)
        // POST／DELETE 到 pins 一樣 405。
        for method in ["POST", "DELETE", "PUT"] {
            let request = BridgeRequest(method: method, path: "/pins/p001",
                                        headers: ["host": "127.0.0.1:19222",
                                                  "authorization": "Bearer \(Self.token)"])
            #expect(BridgeSecurity.validate(request: request, expectedToken: Self.token,
                                            port: Self.port)?.status == 405)
        }
    }

    @Test("路由：/pins、/pins/:id/shot、PATCH /pins/:id；壞 ID → notFound")
    func pinRoutes() {
        #expect(BridgeRoute(path: "/pins") == .pins)
        #expect(BridgeRoute(path: "/pins/") == .pins)
        #expect(BridgeRoute(path: "/pins/p007/shot") == .pinShot("p007"))
        #expect(BridgeRoute(path: "/pins/../shot") == .notFound)
        #expect(BridgeRoute(path: "/pins/p007") == .notFound)
        #expect(BridgeRoute(method: "PATCH", path: "/pins/p007/") == .patchPin("p007"))
        #expect(BridgeRoute(method: "PATCH", path: "/pins/x007") == .notFound)
        #expect(BridgeRoute(method: "PATCH", path: "/tabs") == .notFound)
    }

    @Test("PATCH body：status 只准三個值；至少要有一個欄位")
    func patchBody() throws {
        #expect(try BridgePinPatch.parse(Data(#"{"status":"wontfix"}"#.utf8)) == BridgePinPatch(status: .wontfix, note: nil))
        #expect(try BridgePinPatch.parse(Data(#"{"note":"x","status":null}"#.utf8)) == BridgePinPatch(status: nil, note: "x"))
        for bad in [#"{"status":"deleted"}"#, #"{}"#, "[]", "nope", #"{"note":3}"#, ""] {
            #expect(throws: BridgePinPatch.ParseError.self, "\(bad)") { try BridgePinPatch.parse(Data(bad.utf8)) }
        }
    }

    // MARK: - Overlay script

    /// 只編譯不執行（JavaScriptCore 沒有 DOM）：`new Function(src)` 會做完整語法檢查。
    private func syntaxError(_ source: String) -> String? {
        let context = JSContext()!
        var failure: String?
        context.exceptionHandler = { _, exception in failure = exception?.toString() }
        context.setObject(source, forKeyedSubscript: "__src" as NSString)
        context.evaluateScript("new Function(__src);")
        return failure
    }

    @Test("Overlay JS：toggle／open／sync／close 四段都是合法 JS")
    func overlaySyntax() throws {
        let store = makeStore()
        let pins = [try store.create(draft: elementDraft(text: "含 \"引號\" 同 </script> 同 \u{2028}"), screenshotPNG: nil),
                    try store.create(draft: regionDraft(), screenshotPNG: nil)]
        let json = PinOverlayScript.badgesJSON(pins)
        let scripts = [
            PinOverlayScript.toggleExpression(existingPinsJSON: json, nonce: "abc'\"\\"),
            PinOverlayScript.openExpression(existingPinsJSON: "[]"),
            PinOverlayScript.syncExpression(pinsJSON: json, toast: "已記錄 'p001'\n"),
            PinOverlayScript.syncExpression(pinsJSON: "[]"),
            PinOverlayScript.closeExpression,
        ]
        for script in scripts {
            #expect(syntaxError("return " + script) == nil, "\(script.prefix(80))")
        }
        #expect(syntaxError("return (function(){") != nil)  // 確認檢查器真的會報錯
    }

    @Test("Overlay JS：沒有 overlay 時 sync 回 absent、close 回 off（假 DOM）")
    func overlayRuntimeWithoutHost() {
        let context = JSContext()!
        context.evaluateScript("var window = {}; var document = { getElementById: function () { return null; } };")
        #expect(context.evaluateScript(PinOverlayScript.syncExpression(pinsJSON: "[]"))?.toString() == "absent")
        #expect(context.evaluateScript(PinOverlayScript.closeExpression)?.toString() == "off")
    }

    @Test("Overlay 標記：只帶畫圖需要的欄位；只取同一頁（忽略 #fragment）")
    func overlayBadges() throws {
        let store = makeStore()
        let a = try store.create(draft: elementDraft(url: "http://localhost:5273/orders#x"), screenshotPNG: nil)
        let b = try store.create(draft: regionDraft(), screenshotPNG: nil)
        let page = PinOverlayScript.pins([a, b], forPage: "http://localhost:5273/orders")
        #expect(page.map(\.id) == ["p001"])
        let badges = try JSONDecoder().decode([PinOverlayScript.Badge].self,
                                              from: Data(PinOverlayScript.badgesJSON([a, b]).utf8))
        #expect(badges[0].rect == a.box && badges[0].selector == a.selector)
        #expect(badges[1].rect == b.area && badges[1].anchorSelector == "main > section.stats")
        #expect(!PinOverlayScript.badgesJSON([a]).contains("styles"))
    }

    @Test("Overlay 回程通道：SCOPE:PIN: 前綴與 nonce 都在")
    func overlayEmitsPrefix() {
        #expect(PinOverlayScript.source.contains("'SCOPE:PIN:' + JSON.stringify(message)"))
        #expect(PinOverlayScript.source.contains("message.nonce = NONCE"))
        #expect(PinOverlayScript.source.contains("attachShadow({ mode: 'closed' })"))
    }
}
