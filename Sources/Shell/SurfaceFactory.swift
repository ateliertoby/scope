import AppKit
import CEFContent
import Content

/// 內容層工廠 —— 整個 app 唯一決定「用哪個引擎」的地方。
///
/// M1 之後預設就是 Chromium（`CEFSurface`）。只有在 bundle 裡找不到
/// Chromium Embedded Framework 時才退回 `StubSurface`：`--dump-layout`
/// 這類無頭診斷、以及直接 `swift run` 的情況仍然要能跑。
@MainActor
final class SurfaceFactory {

    private var counter = 0

    /// 每一次建立之後的掛鉤。
    ///
    /// 存在理由只有一個：殼層要為每一個引擎接上回呼（M3 C6 的捲動回報），
    /// 而建立點有三個（新分頁、喚醒、會話恢復）。三個地方各自記得接一次的話，
    /// 總有一個會漏 —— 而漏掉的那個症狀是「那些分頁 ⌘Q 之後回到頂部」。
    var decorate: ((any ContentSurface) -> Void)?

    func make() -> any ContentSurface {
        counter += 1
        let surface: any ContentSurface = CEFEngine.isFrameworkPresent
            ? CEFSurface()
            : StubSurface(index: counter)
        decorate?(surface)
        return surface
    }
}
