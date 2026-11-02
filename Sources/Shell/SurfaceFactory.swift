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

    func make() -> any ContentSurface {
        counter += 1
        if CEFEngine.isFrameworkPresent {
            return CEFSurface()
        }
        return StubSurface(index: counter)
    }
}
