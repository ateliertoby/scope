import AppKit

/// 由自己的視窗取一張「頁面現在的樣子」。
///
/// **為甚麼是視窗截圖而不是視圖截圖**：M3 C0 實測過四個方法，只有
/// `CGWindowListCreateImage` 在**有內容的頁面**上拿到真的像素。
/// `NSView.cacheDisplay` 與 `CALayer.render` 在純色頁上完全正確（紅是紅、
/// 藍是藍），在「文字＋色塊＋漸變」的頁面上只拿到 **1 種顏色** —— 一張白紙。
/// 如果只測純色頁，會得出完全相反的結論。
///
/// **不需要螢幕錄製權限**：同一個進程自己的視窗回得到像素（`AXIsProcessTrusted`
/// 是 false 也一樣）。這是採用這個方法的另一個理由 —— 另一個候選
/// （ScreenCaptureKit）要使用者授權。
///
/// 代價：截圖包含 chrome（分頁列、網址欄），所以一定要按內容區的 rect 裁切。
@MainActor
public enum SnapshotCapture {

    /// 直接綁 C 符號。
    ///
    /// `CGWindowListCreateImage` 在 macOS 14 起標為 deprecated（官方指向
    /// ScreenCaptureKit，但它需要螢幕錄製權限）。把呼叫包在一個
    /// `@available(macOS, deprecated:)` 的函式裡試過 —— 那只把警告推給
    /// **呼叫者**（實測 6 條），沒有解決任何事。繞過匯入宣告就沒有警告，
    /// ABI 仍然是同一個函式。
    @_silgen_name("CGWindowListCreateImage")
    private static func cgWindowListCreateImage(_ bounds: CGRect,
                                                _ option: CGWindowListOption,
                                                _ windowID: CGWindowID,
                                                _ imageOption: CGWindowImageOption) -> Unmanaged<CGImage>?

    /// 取整個視窗（含 chrome）。診斷會用它對照「裁切有沒有對」。
    public static func windowImage(windowNumber: Int) -> CGImage? {
        cgWindowListCreateImage(.null, .optionIncludingWindow,
                                CGWindowID(windowNumber), [.boundsIgnoreFraming])?
            .takeRetainedValue()
    }

    /// 內容區在**視窗座標**的 rect（AppKit 原點在左下）。
    public static func contentRect(in window: NSWindow, content: NSView) -> CGRect {
        content.convert(content.bounds, to: nil)
    }

    /// 內容區的截圖。失敗回 `nil` —— 呼叫者照樣休眠（D2）。
    public static func capture(window: NSWindow, content: NSView) -> CGImage? {
        guard window.windowNumber > 0,
              window.isVisible,
              content.bounds.width >= 1, content.bounds.height >= 1,
              let full = windowImage(windowNumber: window.windowNumber)
        else { return nil }

        // 用「圖片的實際像素 ÷ 視窗的點數」算倍率，不是用 `backingScaleFactor`：
        // 前者對「截圖時剛好接上外接螢幕」這種情況仍然正確，後者會拿現在的
        // 螢幕倍率去解釋一張已經拍好的圖。
        let scale = CGFloat(full.width) / max(1, window.frame.width)
        let rect = contentRect(in: window, content: content)

        // CGWindowListCreateImage 的原點在左上角，AppKit 在左下角。
        let pixel = CGRect(
            x: rect.minX * scale,
            y: (window.frame.height - rect.maxY) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral

        // 越界裁切會得到 nil（或者一張邊緣有黑邊的圖）。夾在圖內，
        // 並且在真的完全對不上時回 nil —— 「一張錯位的圖」比「沒有圖」更差。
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

    // MARK: - 局部裁切（M4 M3 批註截圖）

    /// 頁面的 CSS rect → 內容區截圖裡的像素 rect。
    ///
    /// - `cssRect`：CSS px，原點在視窗（viewport）左上 —— 就是 `getBoundingClientRect()`。
    /// - `viewportSize`：頁面自己說的 `innerWidth × innerHeight`。
    /// - `imageSize`：`capture(window:content:)` 拍到的像素大小。
    ///
    /// 倍率用 `imageSize ÷ viewportSize` 算，不用 `backingScaleFactor`：這樣頁面
    /// 縮放（⌘+，CSS px ≠ point）與 Retina 一併算對。四邊各多留 `padding` CSS px
    /// 當上下文，夾在圖內。輸入不合理（非有限、非正）或夾完是空的 → nil。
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

    /// 內容區截圖裁出 `cssRect`（加 `padding`）那一塊。`content` 應該是**頁面本身**的
    /// view（`surface.view`），這樣圖的左上角就是 CSS 的 (0,0)。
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
