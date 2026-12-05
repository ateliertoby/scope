import Foundation

// M4 M3：瀏覽器原生「指／框」批註的資料與儲存。
//
// 格式刻意跟 `tools/ui-pin-vite/plugins/bridge.js` 的 `.ui/pins.jsonl` + `.ui/TASK.md`
// 一致：同一個專案可以一時用 Vite 插件、一時用 Scope 批註，Agent 讀的是同一份真相。
// 不同的只有兩點：
// 1. 不要求 `file`（外部網站沒有 `data-src`，靠 `selector` + 鄰近文字 + computed style）
// 2. `shot` 是 Scope 視窗的**真實像素**裁切，不是 `html-to-image` 近似圖
//
// 這一層純 Foundation，不碰 AppKit／CEF，所以每一條規則都能直接單元測試。

// MARK: - 資料形狀

public enum PinKind: String, Codable, Sendable, Equatable {
    case element, region
}

public enum PinStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case open, done, wontfix
}

public struct PinRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    var isFinite: Bool { x.isFinite && y.isFinite && w.isFinite && h.isFinite }
}

public struct PinAnchor: Codable, Sendable, Equatable {
    public var file: String?
    public var line: Int?
    public var col: Int?
    public var comp: String?
    public var occ: Int?
    public var selector: String?
    public var tag: String?

    public init(file: String? = nil, line: Int? = nil, col: Int? = nil, comp: String? = nil,
                occ: Int? = nil, selector: String? = nil, tag: String? = nil) {
        self.file = file
        self.line = line
        self.col = col
        self.comp = comp
        self.occ = occ
        self.selector = selector
        self.tag = tag
    }
}

public struct PinInsideItem: Codable, Sendable, Equatable {
    public var file: String?
    public var line: Int?
    public var comp: String?
    public var selector: String?
    public var n: Int

    public init(file: String? = nil, line: Int? = nil, comp: String? = nil,
                selector: String? = nil, n: Int = 1) {
        self.file = file
        self.line = line
        self.comp = comp
        self.selector = selector
        self.n = n
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try? c.decodeIfPresent(String.self, forKey: .file)
        line = try? c.decodeIfPresent(Int.self, forKey: .line)
        comp = try? c.decodeIfPresent(String.self, forKey: .comp)
        selector = try? c.decodeIfPresent(String.self, forKey: .selector)
        n = (try? c.decodeIfPresent(Int.self, forKey: .n)) ?? 1
    }
}

public struct PinEntry: Codable, Sendable, Equatable {
    public static let maxTextLength = 2000

    public var id: String
    public var status: PinStatus
    public var kind: PinKind
    public var url: String
    public var origin: String
    public var page: String
    public var text: String
    public var viewport: String
    public var createdAt: String
    public var updatedAt: String?
    public var note: String?

    // element
    public var file: String?
    public var line: Int?
    public var col: Int?
    public var comp: String?
    public var occ: Int?
    public var total: Int?
    public var rowText: String?
    public var selector: String?
    public var box: PinRect?
    public var styles: String?

    // region
    public var anchor: PinAnchor?
    public var inside: [PinInsideItem]?
    public var rel: PinRect?
    public var area: PinRect?

    /// 相對於儲存位置的截圖路徑（`shots/p001.png` 或 `.ui/shots/p001.png`）。
    public var shot: String?

    public init(id: String, status: PinStatus = .open, kind: PinKind, url: String, origin: String,
                page: String, text: String, viewport: String, createdAt: String,
                updatedAt: String? = nil, note: String? = nil,
                file: String? = nil, line: Int? = nil, col: Int? = nil, comp: String? = nil,
                occ: Int? = nil, total: Int? = nil, rowText: String? = nil, selector: String? = nil,
                box: PinRect? = nil, styles: String? = nil,
                anchor: PinAnchor? = nil, inside: [PinInsideItem]? = nil,
                rel: PinRect? = nil, area: PinRect? = nil, shot: String? = nil) {
        self.id = id
        self.status = status
        self.kind = kind
        self.url = url
        self.origin = origin
        self.page = page
        self.text = String(text.prefix(Self.maxTextLength))
        self.viewport = viewport
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.note = note
        self.file = file
        self.line = line
        self.col = col
        self.comp = comp
        self.occ = occ
        self.total = total
        self.rowText = rowText
        self.selector = selector
        self.box = box
        self.styles = styles
        self.anchor = anchor
        self.inside = inside
        self.rel = rel
        self.area = area
        self.shot = shot
    }

    /// 寬鬆解碼：`ui-pin-vite` 寫的舊 pin 沒有 `url`／`origin`，也可能帶我們不認識的欄位
    /// （`raw`、`elText`）。缺的補預設值，型別不對的欄位當作沒有 —— 一條壞欄位
    /// 不應該令整個列表讀不出來。只有 `id` 是必要的。
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func opt<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? {
            (try? c.decodeIfPresent(type, forKey: key)) ?? nil
        }
        id = try c.decode(String.self, forKey: .id)
        status = opt(PinStatus.self, .status) ?? .open
        kind = opt(PinKind.self, .kind) ?? .element
        url = opt(String.self, .url) ?? ""
        origin = opt(String.self, .origin) ?? ""
        page = opt(String.self, .page) ?? "/"
        text = String((opt(String.self, .text) ?? "").prefix(Self.maxTextLength))
        viewport = opt(String.self, .viewport) ?? ""
        createdAt = opt(String.self, .createdAt) ?? ""
        updatedAt = opt(String.self, .updatedAt)
        note = opt(String.self, .note)
        file = opt(String.self, .file)
        line = opt(Int.self, .line)
        col = opt(Int.self, .col)
        comp = opt(String.self, .comp)
        occ = opt(Int.self, .occ)
        total = opt(Int.self, .total)
        rowText = opt(String.self, .rowText)
        selector = opt(String.self, .selector)
        box = opt(PinRect.self, .box)
        styles = opt(String.self, .styles)
        anchor = opt(PinAnchor.self, .anchor)
        inside = opt([PinInsideItem].self, .inside)
        rel = opt(PinRect.self, .rel)
        area = opt(PinRect.self, .area)
        shot = opt(String.self, .shot)
    }

    /// `p001` → 1。格式不對回 nil。
    public var number: Int? { PinStore.idNumber(id) }

    /// 頁面上那一塊的 CSS rect（element 用 `box`，region 用 `area`）。
    public var cssRect: PinRect? { kind == .region ? (area ?? box) : (box ?? area) }
}

/// Overlay 經 `SCOPE:PIN:` 送來的草稿。**不可信**（頁面可以讀寫自己的 console）：
/// 每個欄位都截長度，`origin` 由 Swift 從 `url` 重算，不收頁面自己說的。
public struct PinDraft: Codable, Sendable, Equatable {
    public var type: String?
    /// 每次開批註模式時 Scope 發給 overlay 的隨機值（見 `PinCoordinator`）。
    public var nonce: String?
    public var kind: PinKind?
    public var text: String
    public var url: String?
    public var page: String?
    public var viewport: String?
    public var viewportW: Double?
    public var viewportH: Double?

    public var file: String?
    public var line: Int?
    public var col: Int?
    public var comp: String?
    public var occ: Int?
    public var total: Int?
    public var rowText: String?
    public var selector: String?
    public var box: PinRect?
    public var styles: String?

    public var anchor: PinAnchor?
    public var inside: [PinInsideItem]?
    public var rel: PinRect?
    public var area: PinRect?

    public init(kind: PinKind? = nil, text: String, url: String? = nil, page: String? = nil,
                viewport: String? = nil, viewportW: Double? = nil, viewportH: Double? = nil,
                file: String? = nil, line: Int? = nil, col: Int? = nil, comp: String? = nil,
                occ: Int? = nil, total: Int? = nil, rowText: String? = nil,
                selector: String? = nil, box: PinRect? = nil, styles: String? = nil,
                anchor: PinAnchor? = nil, inside: [PinInsideItem]? = nil,
                rel: PinRect? = nil, area: PinRect? = nil, nonce: String? = nil) {
        self.type = "create"
        self.nonce = nonce
        self.kind = kind
        self.text = text
        self.url = url
        self.page = page
        self.viewport = viewport
        self.viewportW = viewportW
        self.viewportH = viewportH
        self.file = file
        self.line = line
        self.col = col
        self.comp = comp
        self.occ = occ
        self.total = total
        self.rowText = rowText
        self.selector = selector
        self.box = box
        self.styles = styles
        self.anchor = anchor
        self.inside = inside
        self.rel = rel
        self.area = area
    }

    public enum DecodeError: Error, Equatable {
        case malformed
        case emptyText
        case tooLarge
    }

    /// 解析 overlay 的 payload 上限。正常的 pin 只有幾 KB。
    public static let maxPayloadBytes = 64 * 1024

    /// 解析並驗證：`text` 去空白後不可以是空的。
    public static func decode(_ payload: String) throws -> PinDraft {
        let data = Data(payload.utf8)
        guard data.count <= maxPayloadBytes else { throw DecodeError.tooLarge }
        guard let draft = try? JSONDecoder().decode(PinDraft.self, from: data) else {
            throw DecodeError.malformed
        }
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodeError.emptyText
        }
        return draft
    }

    public var resolvedKind: PinKind { kind ?? (area != nil && box == nil ? .region : .element) }

    /// 要截圖的那一塊（CSS px，視窗左上為原點）。
    public var cropRect: PinRect? {
        let rect = resolvedKind == .region ? (area ?? box) : (box ?? area)
        guard let rect, rect.isFinite else { return nil }
        return rect
    }
}

// MARK: - 儲存

public enum PinStoreError: Error, Equatable {
    case invalidID(String)
    case io(String)
}

/// `pins.jsonl` + `TASK.md` + `shots/`。
///
/// **位置**：預設 `~/Library/Application Support/Scope/Default/pins/`；若 pin 的 origin
/// 在 `~/.config/scope/pin-projects.json` 有映射到一個存在的目錄，就寫進 `<專案>/.ui/`
/// —— 正是 `ui-pin-vite` 用的位置，Agent 在 repo 裡 `cat .ui/TASK.md` 就看得到。
///
/// **ID**：跨所有位置取最大號 +1。這樣 `PATCH /pins/p007` 不需要知道 pin 在哪個專案。
///
/// **永遠不刪 pin**：只改 `status`／`note`（跟 `AGENT.md` 的約定一樣 —— 刪了就沒有 review 紀錄）。
///
/// 不是執行緒安全的：只由主執行緒上的 `PinCoordinator` 使用。
public final class PinStore {

    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Scope/Default/pins", isDirectory: true)
    }

    public static var defaultProjectsConfig: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/scope/pin-projects.json")
    }

    /// 截圖讀取上限（防一個被替換的超大檔案）。
    static let maxShotBytes = 32 * 1024 * 1024

    public let root: URL
    public let projectsConfigURL: URL?
    private let now: () -> Date

    public init(root: URL = PinStore.defaultRoot,
                projectsConfigURL: URL? = PinStore.defaultProjectsConfig,
                now: @escaping () -> Date = Date.init) {
        self.root = root
        self.projectsConfigURL = projectsConfigURL
        self.now = now
    }

    // MARK: ID

    /// `p` + 至少三位數字。這是路徑安全的唯一依據（`shots/<id>.png`）。
    public static func isValidID(_ id: String) -> Bool { idNumber(id) != nil }

    static func idNumber(_ id: String) -> Int? {
        let chars = Array(id.utf8)
        guard chars.count >= 4, chars.count <= 12, chars[0] == UInt8(ascii: "p") else { return nil }
        let digits = chars.dropFirst()
        guard digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return nil }
        return Int(String(decoding: digits, as: UTF8.self))
    }

    static func formatID(_ number: Int) -> String {
        "p" + String(format: "%03d", number)
    }

    // MARK: 位置

    /// 一個儲存位置：資料夾 + `shot` 欄位要加的前綴。
    struct Bucket: Equatable {
        let directory: URL
        /// `shots/` 或 `.ui/shots/`（相對於使用者會看的那個根目錄）。
        let shotPrefix: String

        var pinsFile: URL { directory.appendingPathComponent("pins.jsonl") }
        var taskFile: URL { directory.appendingPathComponent("TASK.md") }
        var shotsDirectory: URL { directory.appendingPathComponent("shots", isDirectory: true) }
        func shotURL(_ id: String) -> URL { shotsDirectory.appendingPathComponent("\(id).png") }
    }

    var defaultBucket: Bucket { Bucket(directory: root, shotPrefix: "shots/") }

    /// `scheme://host[:port]`，小寫；非 http(s) 回空字串。
    public static func origin(of urlString: String) -> String {
        guard let components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty
        else { return "" }
        var origin = "\(scheme)://\(host)"
        if let port = components.port { origin += ":\(port)" }
        return origin
    }

    /// origin → 專案根目錄。只收存在的目錄；設定檔壞了就當沒有（照樣寫到預設位置）。
    public func projectMap() -> [String: URL] {
        guard let configURL = projectsConfigURL,
              let data = try? Data(contentsOf: configURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var map: [String: URL] = [:]
        for (key, value) in raw {
            guard let path = value as? String, !path.isEmpty else { continue }
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let origin = Self.origin(of: key)
            guard !origin.isEmpty else { continue }
            map[origin] = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return map
    }

    func bucket(forOrigin origin: String, map: [String: URL]) -> Bucket {
        if let project = map[origin] {
            return Bucket(directory: project.appendingPathComponent(".ui", isDirectory: true),
                          shotPrefix: ".ui/shots/")
        }
        return defaultBucket
    }

    /// 預設位置排第一，專案按路徑排序；同一個專案被兩個 origin 映射只算一次。
    func allBuckets(map: [String: URL]) -> [Bucket] {
        var buckets = [defaultBucket]
        let projects = Set(map.values.map { $0.path }).sorted()
        for path in projects {
            buckets.append(Bucket(directory: URL(fileURLWithPath: path, isDirectory: true)
                                    .appendingPathComponent(".ui", isDirectory: true),
                                  shotPrefix: ".ui/shots/"))
        }
        return buckets
    }

    // MARK: 讀

    /// 原始行（保留我們不認識的欄位，改 status 時原樣寫回）。
    func readLines(_ bucket: Bucket) -> [String] {
        guard let text = try? String(contentsOf: bucket.pinsFile, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func readPins(_ bucket: Bucket) -> [PinEntry] {
        let decoder = JSONDecoder()
        return readLines(bucket).compactMap { try? decoder.decode(PinEntry.self, from: Data($0.utf8)) }
    }

    /// 所有位置的 pin，按編號排（同號按位置次序）。
    ///
    /// `url`：比對時去掉 `#fragment`；pin 的網址以它**開頭**就算（所以
    /// `?url=http://localhost:5273` 可以列出整個站）。
    public func list(status: PinStatus? = nil, url: String? = nil) -> [PinEntry] {
        let buckets = allBuckets(map: projectMap())
        var all: [(Int, Int, PinEntry)] = []
        for (index, bucket) in buckets.enumerated() {
            for pin in readPins(bucket) {
                all.append((pin.number ?? Int.max, index, pin))
            }
        }
        let filter = url.map(Self.stripFragment).flatMap { $0.isEmpty ? nil : $0 }
        return all
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            .map(\.2)
            .filter { status == nil || $0.status == status }
            .filter { pin in
                guard let filter else { return true }
                return Self.stripFragment(pin.url).hasPrefix(filter)
            }
    }

    public static func stripFragment(_ url: String) -> String {
        guard let hash = url.firstIndex(of: "#") else { return url }
        return String(url[..<hash])
    }

    // MARK: 寫

    nonisolated(unsafe) static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func timestamp() -> String {
        // ISO8601DateFormatter 不是 Sendable，但只在這個（主執行緒）物件裡用。
        Self.timestampFormatter.string(from: now())
    }

    private static func clip(_ value: String?, _ limit: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(limit))
    }

    /// 頁面給的 rect 只收有限數字（`NaN` 會令 JSONEncoder 失敗）。
    private static func finite(_ rect: PinRect?) -> PinRect? {
        guard let rect, rect.isFinite else { return nil }
        return rect
    }

    private static func sanitize(_ anchor: PinAnchor?) -> PinAnchor? {
        guard var anchor else { return nil }
        anchor.file = clip(anchor.file, 500)
        anchor.comp = clip(anchor.comp, 200)
        anchor.selector = clip(anchor.selector, 500)
        anchor.tag = clip(anchor.tag, 100)
        return anchor
    }

    /// 由草稿建立 pin：配號 → 寫截圖 → 原子更新 `pins.jsonl` 與 `TASK.md`。
    @discardableResult
    public func create(draft: PinDraft, screenshotPNG: Data?) throws -> PinEntry {
        let map = projectMap()
        let buckets = allBuckets(map: map)
        let maxNumber = buckets.flatMap(readPins).compactMap(\.number).max() ?? 0
        let id = Self.formatID(maxNumber + 1)

        let url = Self.clip(draft.url, 2000) ?? ""
        let origin = Self.origin(of: url)
        let bucket = bucket(forOrigin: origin, map: map)
        let kind = draft.resolvedKind
        let viewport = Self.clip(draft.viewport, 40)
            ?? {
                guard let w = draft.viewportW, let h = draft.viewportH, w.isFinite, h.isFinite else { return "" }
                return "\(Int(w.rounded()))×\(Int(h.rounded()))"
            }()

        var pin = PinEntry(
            id: id,
            status: .open,
            kind: kind,
            url: url,
            origin: origin,
            page: Self.clip(draft.page, 1000) ?? (URLComponents(string: url)?.path).flatMap { $0.isEmpty ? nil : $0 } ?? "/",
            text: draft.text.trimmingCharacters(in: .whitespacesAndNewlines),
            viewport: viewport,
            createdAt: timestamp(),
            styles: Self.clip(draft.styles, 2000)
        )
        switch kind {
        case .element:
            pin.file = Self.clip(draft.file, 500)
            pin.line = draft.line
            pin.col = draft.col
            pin.comp = Self.clip(draft.comp, 200)
            pin.occ = draft.occ
            pin.total = draft.total
            pin.rowText = Self.clip(draft.rowText, 300)
            pin.selector = Self.clip(draft.selector, 500)
            pin.box = Self.finite(draft.box)
        case .region:
            pin.anchor = Self.sanitize(draft.anchor)
            pin.inside = draft.inside.map { items in
                items.prefix(10).map { item in
                    PinInsideItem(file: Self.clip(item.file, 500), line: item.line,
                                  comp: Self.clip(item.comp, 200),
                                  selector: Self.clip(item.selector, 500), n: max(1, item.n))
                }
            }
            pin.rel = Self.finite(draft.rel)
            pin.area = Self.finite(draft.area)
            pin.selector = Self.clip(draft.selector, 500)
        }

        try ensureDirectory(bucket.directory)
        if let png = screenshotPNG, !png.isEmpty, png.count <= Self.maxShotBytes {
            try ensureDirectory(bucket.shotsDirectory)
            try write(png, to: bucket.shotURL(id))
            pin.shot = bucket.shotPrefix + "\(id).png"
        }

        let line = try encodeLine(pin)
        var lines = readLines(bucket)
        lines.append(line)
        try flush(lines: lines, to: bucket)
        return pin
    }

    /// 改 `status`／`note`。找不到回 nil；ID 格式不對丟 `invalidID`。
    ///
    /// 只改那一行的三個欄位，其他欄位（包括我們不認識的）原樣保留。
    public func update(id: String, status: PinStatus?, note: String?) throws -> PinEntry? {
        guard Self.isValidID(id) else { throw PinStoreError.invalidID(id) }
        for bucket in allBuckets(map: projectMap()) {
            var lines = readLines(bucket)
            for (index, line) in lines.enumerated() {
                guard var object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      object["id"] as? String == id
                else { continue }
                if let status { object["status"] = status.rawValue }
                if let note = Self.clip(note, PinEntry.maxTextLength) { object["note"] = note }
                object["updatedAt"] = timestamp()
                let data = try JSONSerialization.data(withJSONObject: object,
                                                      options: [.sortedKeys, .withoutEscapingSlashes])
                let updated = String(decoding: data, as: UTF8.self)
                lines[index] = updated
                try flush(lines: lines, to: bucket)
                return try JSONDecoder().decode(PinEntry.self, from: data)
            }
        }
        return nil
    }

    /// `shots/<id>.png` 的內容。ID 格式不對、檔案是 symlink、太大：一律 nil。
    ///
    /// 刻意**不用** pin 的 `shot` 欄位組路徑：那是寫進檔案的字串，可以被改成 `../../x`。
    public func screenshotData(for id: String) -> Data? {
        guard Self.isValidID(id) else { return nil }
        for bucket in allBuckets(map: projectMap()) {
            let path = bucket.shotURL(id).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size > 0, info.st_size <= off_t(Self.maxShotBytes)
            else { continue }
            if let data = FileManager.default.contents(atPath: path) { return data }
        }
        return nil
    }

    // MARK: 底層

    private func encodeLine(_ pin: PinEntry) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(pin), as: UTF8.self)
        } catch {
            throw PinStoreError.io("encode: \(error)")
        }
    }

    private func ensureDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw PinStoreError.io("mkdir \(url.path): \(error.localizedDescription)")
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw PinStoreError.io("write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func flush(lines: [String], to bucket: Bucket) throws {
        try ensureDirectory(bucket.directory)
        let body = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        try write(Data(body.utf8), to: bucket.pinsFile)
        let pins = lines.compactMap { try? JSONDecoder().decode(PinEntry.self, from: Data($0.utf8)) }
        try write(Data(renderTaskMarkdown(pins).utf8), to: bucket.taskFile)
    }

    // MARK: TASK.md

    /// 人讀／Agent 讀版。結構跟 `ui-pin-vite` 的 `toTaskMarkdown` 一樣（待處理詳列、
    /// 已完成一行一條），多了外部網站（沒有 `data-src`）的寫法：用網址 + selector 定位。
    ///
    /// 沒有「產生時間」：用 pin 自己最後的時間戳，同一份資料永遠產生同一份檔案。
    public func renderTaskMarkdown(_ pins: [PinEntry]) -> String {
        Self.renderTaskMarkdown(pins)
    }

    public static func renderTaskMarkdown(_ pins: [PinEntry]) -> String {
        let open = pins.filter { $0.status == .open }
        let closed = pins.filter { $0.status != .open }
        let stamp = pins.map { $0.updatedAt ?? $0.createdAt }.max() ?? ""

        var lines = [
            "# UI 批註 · 待處理",
            "",
            "> 由 Scope 批註模式（⌥⇧I）自動產生\(stamp.isEmpty ? "" : "（最後更新 \(stamp)）")。"
                + "原始資料在 `pins.jsonl`，唔好手改本檔。",
            "> 改完用 `scope-ctx pin-done <id> \"改咗乜\"`（或 `PATCH /pins/<id>`）回寫；狀態只准 open / done / wontfix。",
            "",
            "## 待處理（\(open.count)）",
            "",
        ]
        if open.isEmpty {
            lines += ["（暫時冇）", ""]
        } else {
            for pin in open { lines.append(format(pin)) }
        }
        if !closed.isEmpty {
            lines += ["## 已完成（\(closed.count)）", ""]
            for pin in closed {
                let mark = pin.status == .wontfix ? " · wontfix" : ""
                let note = pin.note.map { " → \(oneLine($0))" } ?? ""
                lines.append("- \(pin.id)\(mark) · `\(oneLine(location(pin)))` · \(oneLine(pin.text))\(note)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Markdown 裡不能讓頁面給的字串換行（否則一條 pin 可以偽造另一條的標題）。
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .replacingOccurrences(of: "`", with: "'")
    }

    static func sourceRef(file: String?, line: Int?, col: Int?) -> String? {
        guard let file, !file.isEmpty else { return nil }
        var ref = file
        if let line, line > 0 { ref += ":\(line)" }
        if let col, col > 0, line != nil { ref += ":\(col)" }
        return ref
    }

    static func location(_ pin: PinEntry) -> String {
        if pin.kind == .region {
            if let anchor = pin.anchor {
                return sourceRef(file: anchor.file, line: anchor.line, col: nil)
                    ?? anchor.selector ?? pin.selector ?? pin.page
            }
            return pin.selector ?? pin.page
        }
        return sourceRef(file: pin.file, line: pin.line, col: nil) ?? pin.selector ?? pin.page
    }

    static func rectText(_ rect: PinRect) -> String {
        "\(Int(rect.w.rounded()))×\(Int(rect.h.rounded())) @ (\(Int(rect.x.rounded())),\(Int(rect.y.rounded())))"
    }

    static func format(_ pin: PinEntry) -> String {
        var out: [String] = []
        let shotLine = pin.shot.map { "- 截圖：`\($0)`（Scope 視窗真實像素裁切，四邊多留 24 CSS px；像素 = CSS px × 裝置倍率）" }
        let pageLine = pin.url.isEmpty ? nil : "- 頁面：\(oneLine(pin.url))"

        if pin.kind == .region {
            func pct(_ value: Double?) -> String { "\(Int(((value ?? 0) * 100).rounded()))%" }
            out.append("### \(pin.id) · \(pin.status.rawValue) · 範圍")
            out.append("- 要求：\(oneLine(pin.text))")
            if let pageLine { out.append(pageLine) }
            if let anchor = pin.anchor {
                if let ref = sourceRef(file: anchor.file, line: anchor.line, col: anchor.col) {
                    out.append("- 範圍底：`\(oneLine(ref))`" + (anchor.comp.map { " （元件 \(oneLine($0))）" } ?? ""))
                }
                if let selector = anchor.selector {
                    out.append("- 範圍底選擇器：`\(oneLine(selector))`")
                }
            } else {
                out.append("- 範圍底：（冇元素完全包住個框，只知座標）")
            }
            out.append("- 相對位置：左 \(pct(pin.rel?.x)) · 上 \(pct(pin.rel?.y)) · 闊 \(pct(pin.rel?.w)) · 高 \(pct(pin.rel?.h))")
            if let area = pin.area {
                out.append("- 實際大小：\(Int(area.w.rounded()))×\(Int(area.h.rounded())) CSS px · 頁面 \(pin.viewport.isEmpty ? "—" : pin.viewport)")
            }
            let inside = pin.inside ?? []
            if inside.isEmpty {
                out.append("- 範圍內元素：（冇，當「講空間關係」處理）")
            } else {
                out.append("- 範圍內元素（\(inside.count) 種）：")
                for (index, item) in inside.enumerated() {
                    let ref = sourceRef(file: item.file, line: item.line, col: nil).map { " `\(oneLine($0))`" } ?? ""
                    let selector = item.selector.map { " `\(oneLine($0))`" } ?? ""
                    let count = item.n > 1 ? " ×\(item.n)" : ""
                    out.append("  \(index + 1). \(oneLine(item.comp ?? "?"))\(ref.isEmpty ? selector : ref)\(count)")
                }
            }
            if let styles = pin.styles { out.append("- 範圍底容器樣式：\(oneLine(styles))") }
        } else {
            out.append("### \(pin.id) · \(pin.status.rawValue)")
            out.append("- 要求：\(oneLine(pin.text))")
            if let pageLine { out.append(pageLine) }
            if let ref = sourceRef(file: pin.file, line: pin.line, col: pin.col) {
                out.append("- 位置：`\(oneLine(ref))`" + (pin.comp.map { " （元件 \(oneLine($0))）" } ?? ""))
            } else {
                out.append("- 位置：（外部網頁，冇 `data-src`；靠選擇器 + 該筆文字定位）")
            }
            if let total = pin.total, total > 1 {
                out.append("- 實例：第 \((pin.occ ?? 0) + 1) / \(total) 個（同一行渲染多個，改咗會一齊變）")
            }
            if let row = pin.rowText { out.append("- 該筆資料：\(oneLine(row))") }
            if let selector = pin.selector { out.append("- 選擇器：`\(oneLine(selector))`") }
            out.append("- 尺寸：\(pin.box.map(rectText) ?? "—") · 頁面 \(pin.viewport.isEmpty ? "—" : pin.viewport)")
            if let styles = pin.styles { out.append("- 樣式：\(oneLine(styles))") }
        }
        if let shotLine { out.append(shotLine) }
        if let note = pin.note { out.append("- 處理記錄：\(oneLine(note))") }
        out.append("")
        return out.joined(separator: "\n")
    }
}
