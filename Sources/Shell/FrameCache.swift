import AppKit
import Browser
import Foundation

/// 「上一次離開這個分頁時，畫面是甚麼樣」。
///
/// **為甚麼不在休眠那一刻才截圖**：休眠的對象一定是背景分頁，而
/// `CGWindowListCreateImage`（C0／C2 唯一有效的方法）截的是**視窗** ——
/// 那一刻視窗上顯示的是前台那個分頁。照這個做法休眠，使用者喚醒分頁時會見到
/// **另一個網站**的畫面。那比「冇圖的文字卡片」嚴重得多：一張錯的截圖是一個
/// 看起來完全正常的謊言。
///
/// 所以圖在**分頁離開前台的那一刻**截（那時它仍然在螢幕上），編碼之後留在
/// 記憶體，休眠時才寫入磁碟。
///
/// **為甚麼是編碼後的 PNG 而不是 `CGImage`**：一張 2360×1392 的解碼圖是 14MB，
/// 10 個背景分頁就是 140MB —— 比這些分頁本身的 renderer 還要貴。編碼之後是
/// 0.1–1MB。編碼在背景佇列做（一次 ~50ms），不佔主執行緒。
///
/// **為甚麼要 generation**：快速連按 ⌘1 ⌘2 會令同一個分頁在第一次編碼完成之前
/// 再被截一次。沒有這個計數，兩次編碼完成的次序決定你見到哪一張圖 ——
/// 而那個「偶爾見到上一頁」的 bug 在自動化裡幾乎不可能重現。
@MainActor
final class FrameCache {

    struct Frame: Sendable, Equatable {
        let data: Data
        let width: Int
        let height: Int
        let capturedAt: Date
        let downscales: Int
    }

    private var frames: [UUID: Frame] = [:]
    /// 每個分頁最後一次「已排隊編碼」的編號。
    private var generations: [UUID: Int] = [:]

    /// 正在背景編碼的分頁。
    ///
    /// 為甚麼要有這一格：截圖之後 PNG 是在背景佇列編碼的（~30–50ms）。
    /// 若休眠掃描剛好在編碼完成之前挑中它，`take` 會拿到 nil，而 nil 的
    /// 意思對呼叫者來說是「這一次沒有 snapshot」—— 於是那個分頁降級成文字
    /// 卡片。C4 實測：門檻 0 秒＋掃描 0.3 秒時十次裡面有兩次是「card」，
    /// 而原因與休眠完全無關。
    private var encoding: Set<UUID> = []

    /// 診斷：排過幾次、丟棄幾次（被更新的版本取代）、編碼失敗幾次。
    private(set) var requestedCount = 0
    private(set) var supersededCount = 0
    private(set) var failureCount = 0

    /// 現在快取住幾張、共幾 bytes（`Data` 是 copy-on-write，這裡只是記帳）。
    var count: Int { frames.count }
    var totalBytes: Int { frames.values.reduce(0) { $0 + $1.data.count } }

    /// 截到一張圖 → 排隊編碼。**呼叫時圖必須仍然在螢幕上**。
    func store(_ image: CGImage, for id: UUID, now: Date = Date()) {
        requestedCount += 1
        let generation = (generations[id] ?? 0) + 1
        generations[id] = generation

        // `CGImage` 不是 `Sendable`，但它在建立之後是不變的；跨佇列只讀
        // 像素，沒有任何一方會改它。用盒子把它帶過去，而不是在背景重新截圖
        // （那時畫面已經不是它了）。
        final class Box: @unchecked Sendable {
            let image: CGImage
            init(_ image: CGImage) { self.image = image }
        }
        let box = Box(image)
        encoding.insert(id)
        let maxBytes = SnapshotStore.defaultMaxBytes
        let maxWidth = SnapshotStore.defaultMaxWidth

        DispatchQueue.global(qos: .utility).async {
            let encoded = SnapshotStore.encodePNG(box.image, maxBytes: maxBytes, maxWidth: maxWidth)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.encoding.remove(id)
                    guard self.generations[id] == generation else {
                        // 已經有更新的一張在路上或者已經存好 —— 這張丟掉。
                        self.supersededCount += 1
                        return
                    }
                    guard let encoded else {
                        self.failureCount += 1
                        NSLog("[scope] 快照：離開前台時的 PNG 編碼失敗（%@）", String(id.uuidString.prefix(8)))
                        return
                    }
                    self.frames[id] = Frame(data: encoded.data,
                                            width: encoded.width,
                                            height: encoded.height,
                                            capturedAt: now,
                                            downscales: encoded.downscales)
                }
            }
        }
    }

    /// 取走一張（休眠時用）。**取走而不是複製**：圖之後不會再用到，
    /// 留著只會令「休眠分頁的額外記憶體」這條預算計錯。
    func take(for id: UUID) -> Frame? {
        generations[id] = nil
        return frames.removeValue(forKey: id)
    }

    /// 看看就好，不取走（診斷用）。
    func peek(for id: UUID) -> Frame? { frames[id] }

    /// 這個分頁的圖仍然在背景編碼中（還沒有可以 take 的東西）。
    func isEncoding(_ id: UUID) -> Bool { encoding.contains(id) }

    func discard(for id: UUID) {
        frames.removeValue(forKey: id)
        encoding.remove(id)
        generations.removeValue(forKey: id)
    }

    /// 診斷用：把 PNG 解碼，讀中心那一點的顏色。
    ///
    /// 這一條存在的理由很具體：**驗「截到的是離開那一刻那一頁」**。
    /// 「有冇圖」驗不到它 —— 一張拍到隔壁分頁的圖也是有圖。
    static func centerPixel(of data: Data) -> (r: Int, g: Int, b: Int)? {
        guard let rep = NSBitmapImageRep(data: data), let cg = rep.cgImage else { return nil }
        let width = cg.width, height = cg.height
        guard width > 1, height > 1,
              let centre = cg.cropping(to: CGRect(x: width / 2, y: height / 2, width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1,
                                      bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(centre, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }
}
