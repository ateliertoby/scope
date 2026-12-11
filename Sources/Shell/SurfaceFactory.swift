import AppKit
import CEFContent
import Content

/// 唯一決定用哪個引擎的地方。預設是 `CEFSurface`；找不到 Chromium Embedded Framework 時才退回 `StubSurface`。
@MainActor
final class SurfaceFactory {

    private var counter = 0

    /// 每一次建立之後的掛鉤：建立點有多個，在這裡接回呼才不會漏。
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
