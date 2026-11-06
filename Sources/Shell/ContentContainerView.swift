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
            // 同一個分頁換了 surface（會話恢復：休眠 → 真引擎）時，舊的 view
            // **一定要移除**。只把新的加上去會令舊的留在 superview 裡 ——
            // 它不再參與 layout，但會蓋在新的 view 之上或之下，症狀是
            // 「頁面載入了，但畫面仍然顯示上一個東西」。這一條在 C4 之前
            // 不可能發生（surface 從來不換），所以之前沒有人發現。
            if let previous = installed[tab.id], previous !== target {
                previous.removeFromSuperview()
            }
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
