import AppKit

/// 由自己的視窗截取頁面畫面，不需要螢幕錄製權限。
/// 只有 `CGWindowListCreateImage` 拿得到真的像素；`cacheDisplay` 與 `CALayer.render` 對 CEF 內容只會得到白紙。
/// 截圖包含分頁列與網址欄，所以要按內容區裁切。
@MainActor
public enum SnapshotCapture {

    /// 直接綁 C 符號：這個 API 已 deprecated，而替代的 ScreenCaptureKit 需要螢幕錄製權限。
    @_silgen_name("CGWindowListCreateImage")
    private static func cgWindowListCreateImage(_ bounds: CGRect,
                                                _ option: CGWindowListOption,
                                                _ windowID: CGWindowID,
                                                _ imageOption: CGWindowImageOption) -> Unmanaged<CGImage>?

    /// 整個視窗，含分頁列與工具列。
    public static func windowImage(windowNumber: Int) -> CGImage? {
        cgWindowListCreateImage(.null, .optionIncludingWindow,
                                CGWindowID(windowNumber), [.boundsIgnoreFraming])?
            .takeRetainedValue()
    }

    /// **視窗座標**（AppKit 原點在左下）。
    public static func contentRect(in window: NSWindow, content: NSView) -> CGRect {
        content.convert(content.bounds, to: nil)
    }

    /// 失敗回 `nil`，呼叫者照樣休眠。
    public static func capture(window: NSWindow, content: NSView) -> CGImage? {
        guard window.windowNumber > 0,
              window.isVisible,
              content.bounds.width >= 1, content.bounds.height >= 1,
              let full = windowImage(windowNumber: window.windowNumber)
        else { return nil }

        // 用圖片的實際像素算倍率，不用 `backingScaleFactor`：後者可能已經因為換螢幕而改變。
        let scale = CGFloat(full.width) / max(1, window.frame.width)
        let rect = contentRect(in: window, content: content)

        // 截圖的原點在左上角，AppKit 在左下角。
        let pixel = CGRect(
            x: rect.minX * scale,
            y: (window.frame.height - rect.maxY) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral

        // 夾在圖內；對不上就回 nil，錯位的圖比沒有圖更差。
        let bounds = CGRect(x: 0, y: 0, width: full.width, height: full.height)
        let clamped = pixel.intersection(bounds)
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1,
              clamped.width >= pixel.width - 2, clamped.height >= pixel.height - 2
        else {
            NSLog("[scope] snapshot：裁切範圍 (%.0f,%.0f %.0fx%.0f) 超出視窗圖 (%.0fx%.0f)",
                  pixel.minX, pixel.minY, pixel.width, pixel.height,
                  CGFloat(full.width), CGFloat(full.height))
            return nil
        }
        return full.cropping(to: clamped)
    }

    // MARK: - 局部裁切

    /// 頁面的 CSS rect → 內容區截圖裡的像素 rect，四邊各留 `padding` CSS px 並夾在圖內。
    ///
    /// - `cssRect`：原點在 viewport 左上（`getBoundingClientRect()`）。
    /// - `viewportSize`：頁面的 `innerWidth × innerHeight`；倍率由它算出，頁面縮放與 Retina 才一併算對。
    ///
    /// 輸入不合理或夾完是空的 → nil。
    nonisolated public static func cropRect(cssRect: CGRect, viewportSize: CGSize, imageSize: CGSize,
                                            padding: CGFloat = 24) -> CGRect? {
        let values = [cssRect.origin.x, cssRect.origin.y, cssRect.width, cssRect.height,
                      viewportSize.width, viewportSize.height, imageSize.width, imageSize.height, padding]
        guard values.allSatisfy(\.isFinite),
              viewportSize.width > 0, viewportSize.height > 0,
              imageSize.width >= 1, imageSize.height >= 1,
              cssRect.width > 0, cssRect.height > 0
        else { return nil }

        let scaleX = imageSize.width / viewportSize.width
        let scaleY = imageSize.height / viewportSize.height
        let pad = max(0, padding)
        let expanded = cssRect.standardized.insetBy(dx: -pad, dy: -pad)
        let pixel = CGRect(x: expanded.minX * scaleX,
                           y: expanded.minY * scaleY,
                           width: expanded.width * scaleX,
                           height: expanded.height * scaleY).integral
        let clamped = pixel.intersection(CGRect(origin: .zero, size: imageSize))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return clamped
    }

    /// `content` 應該是頁面本身的 view（`surface.view`），圖的左上角才是 CSS 的 (0,0)。
    public static func captureCrop(window: NSWindow, content: NSView, cssRect: CGRect,
                                   viewportSize: CGSize, padding: CGFloat = 24) -> CGImage? {
        guard let image = capture(window: window, content: content),
              let rect = cropRect(cssRect: cssRect, viewportSize: viewportSize,
                                  imageSize: CGSize(width: image.width, height: image.height),
                                  padding: padding)
        else { return nil }
        return image.cropping(to: rect)
    }
}
