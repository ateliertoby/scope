import AppKit
import Content
import Testing

/// `SnapshotSurface` 的兩個承諾，兩個都與 G5 的 30MB 預算直接有關：
///
/// 1. **未顯示時不解碼。** 9 個休眠分頁各自持有一張 2360×1520 的解碼圖就是
///    126MB —— 預算爆掉 4 倍，而且爆得毫無意義（那些圖 99% 的時間沒有人看）。
/// 2. **離開視窗就放掉。** 只有「用到才解碼」是不夠的：解碼之後一直留住，
///    結果與第 1 點一樣。
///
/// 兩條都只能靠計數器驗 —— 「有冇圖」在兩種實作下都是「有」。
@MainActor
struct SnapshotSurfaceTests {

    private static let state = HibernatedState(
        url: URL(string: "https://example.com/page")!,
        title: "Page",
        snapshotName: "x.png",
        hibernatedAt: Date(timeIntervalSince1970: 1_000),
        reason: "測試"
    )

    private func makeImage() -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 8, height: 8,
                                  bitsPerComponent: 8, bytesPerRow: 32, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return ctx.makeImage()
    }

    @Test func 未顯示時不解碼() {
        var calls = 0
        let surface = SnapshotSurface(state: Self.state) { [self] in
            calls += 1
            return makeImage()
        }
        #expect(calls == 0, "建立 surface 不應該讀圖：休眠分頁不會被顯示")
        #expect(!surface.debugImageLoaded)
        #expect(surface.hibernatedState == Self.state)
    }

    @Test func 掛上視窗才解碼而且離開就放掉() throws {
        let image = try #require(makeImage())
        var calls = 0
        let surface = SnapshotSurface(state: Self.state) {
            calls += 1
            return image
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = surface
        #expect(calls == 1, "掛上視窗 = 要顯示，這時才讀一次")
        #expect(surface.debugImageLoaded)
        #expect(surface.debugDecodeCount == 1)

        // 再掛一次同一個視窗不應該重讀（`viewDidMoveToWindow` 可能重複觸發）。
        surface.removeFromSuperview()
        #expect(surface.debugReleaseCount == 1, "離開視窗之後不可以留住 14MB 的 bitmap")
        #expect(!surface.debugImageLoaded)

        window.contentView = surface
        #expect(calls == 2)
        #expect(surface.debugDecodeCount == 2)
    }

    @Test func 讀不到圖時是空白卡片而不是崩潰() {
        let surface = SnapshotSurface(state: Self.state) { nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = surface
        #expect(!surface.debugImageLoaded, "冇圖就係冇圖，唔可以當成已解碼")
        #expect(surface.debugReleaseCount == 0)
        // 休眠分頁的介面契約：沒有上一頁、載入不會真的載入。
        #expect(!surface.canGoBack)
        #expect(!surface.canGoForward)
        surface.load(URL(string: "https://example.com/other")!)
        #expect(surface.currentURL?.absoluteString == "https://example.com/other")
    }

    /// 兩種休眠 surface 都要滿足同一個標記 protocol —— 殼層靠它認出
    /// 「這個分頁沒有引擎」，寫死 `is HibernatedSurface` 會漏掉有圖那種。
    @Test func 兩種休眠表面都是DormantSurface() {
        let card = HibernatedSurface(url: Self.state.url, title: "Page")
        let picture = SnapshotSurface(state: Self.state) { nil }
        #expect(card is any DormantSurface)
        #expect(picture is any DormantSurface)
        #expect(card.hibernatedState == nil, "會話恢復的分頁沒有休眠狀態可言")
    }
}
