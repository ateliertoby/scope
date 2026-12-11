import AppKit
import Browser
import Foundation

/// 每個分頁上一次離開前台時的畫面。
///
/// - 不在休眠時才截：截圖截的是**視窗**，那時顯示的是另一個分頁。
/// - 存編碼後的 PNG 而不是 `CGImage`：解碼後的圖大一個數量級以上。編碼在背景佇列做。
/// - `generation` 令快速切換時較舊的編碼結果不會蓋掉較新的。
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
    private var generations: [UUID: Int] = [:]

    /// 正在背景編碼的分頁。沒有它，休眠掃描會把「未編碼完」當成「沒有 snapshot」。
    private var encoding: Set<UUID> = []

    /// 診斷用的計數。
    private(set) var requestedCount = 0
    private(set) var supersededCount = 0
    private(set) var failureCount = 0

    var count: Int { frames.count }
    var totalBytes: Int { frames.values.reduce(0) { $0 + $1.data.count } }

    /// 截到的圖排隊編碼。
    func store(_ image: CGImage, for id: UUID, now: Date = Date()) {
        requestedCount += 1
        let generation = (generations[id] ?? 0) + 1
        generations[id] = generation

        // `CGImage` 不是 `Sendable`，但建立之後不變，跨佇列只讀是安全的。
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
                        // 已經有更新的一張，這張丟掉。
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

    /// **取走而不是複製**：之後不會再用到，留著只會佔記憶體。
    func take(for id: UUID) -> Frame? {
        generations[id] = nil
        return frames.removeValue(forKey: id)
    }

    /// 診斷用：不取走。
    func peek(for id: UUID) -> Frame? { frames[id] }

    func isEncoding(_ id: UUID) -> Bool { encoding.contains(id) }

    func discard(for id: UUID) {
        frames.removeValue(forKey: id)
        encoding.remove(id)
        generations.removeValue(forKey: id)
    }

    /// 診斷用：中心點的顏色，驗截到的是**離開那一刻那一頁**。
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
