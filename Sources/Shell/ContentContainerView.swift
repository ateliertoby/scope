import AppKit
import Browser

/// 內容區容器。
///
/// 關鍵設計：**切換 tab 時不銷毀其他 surface 的 view，只隱藏**。
/// 這是「切換後回來，頁面狀態還在」的唯一做法，也是 M1 接上 CEF 之後
/// 不必重新載入頁面的前提。view 的銷毀只發生在 tab 真的被關閉時。
@MainActor
final class ContentContainerView: NSView {

    private var installed: [UUID: NSView] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    func show(tab: TabModel) {
        let target = tab.surface.view

        if installed[tab.id] !== target {
            installed[tab.id] = target
            addSubview(target)
            target.autoresizingMask = [.width, .height]
        }

        for (id, view) in installed where id != tab.id {
            view.isHidden = true
        }

        target.isHidden = false
        target.frame = bounds
    }

    /// 移除已關閉 tab 的 view，避免記憶體累積。
    func prune(keeping ids: Set<UUID>) {
        for id in installed.keys where !ids.contains(id) {
            installed[id]?.removeFromSuperview()
            installed[id] = nil
        }
    }

    func hideAll() {
        for view in installed.values {
            view.isHidden = true
        }
    }

    /// 診斷用：目前已掛載的 surface 數量。
    var installedCount: Int { installed.count }
}
