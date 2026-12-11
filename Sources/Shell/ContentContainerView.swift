import AppKit
import Browser

/// 內容區容器。**切換 tab 時只隱藏其他 surface 的 view，不銷毀**，頁面狀態才留得住。
@MainActor
final class ContentContainerView: NSView {

    private var installed: [UUID: NSView] = [:]

    /// 還原中蓋在最上面的 snapshot。引擎的 view 要真的掛在視窗裡才會有第一幀，
    /// 但載入完成之前是一片白，所以由 overlay 蓋住它。
    private var overlays: [UUID: NSView] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未實作")
    }

    func show(tab: TabModel) {
        let target = tab.surface.view
        let overlay = overlays[tab.id]

        if installed[tab.id] !== target {
            // 同一個分頁換了 surface 時，舊的 view **一定要移除**，否則會留在容器裡遮住新的。
            // 但舊的 view 若是 overlay 就**不可以拆**，它正是現在要顯示的東西。
            if let previous = installed[tab.id], previous !== target, previous !== overlay {
                previous.removeFromSuperview()
            }
            installed[tab.id] = target
            addSubview(target)
            target.autoresizingMask = [.width, .height]
        }

        if let overlay {
            // 一定放在最上：上面可能剛剛把引擎加了進來。
            addSubview(overlay, positioned: .above, relativeTo: nil)
            overlay.autoresizingMask = [.width, .height]
            overlay.frame = bounds
            overlay.isHidden = false
        }

        for (id, view) in installed where id != tab.id {
            view.isHidden = true
        }
        for (id, view) in overlays where id != tab.id {
            view.isHidden = true
        }

        target.isHidden = false
        target.frame = bounds
    }

    /// 把**背景**分頁隱藏地掛進容器：CEF 的 browser 要等 view 進了視窗才會建立。
    func installHidden(tab: TabModel) {
        let target = tab.surface.view
        guard installed[tab.id] !== target else { return }
        if let previous = installed[tab.id], previous !== overlays[tab.id] {
            previous.removeFromSuperview()
        }
        // 先隱藏再加入，不可以有一幀蓋在前景分頁上。
        target.isHidden = true
        target.autoresizingMask = [.width, .height]
        target.frame = bounds
        addSubview(target)
        installed[tab.id] = target
    }

    /// 蓋上／收起還原中的 overlay；`nil` = 收起。
    func setOverlay(_ view: NSView?, for id: UUID) {
        if let view {
            overlays[id] = view
            if view.superview !== self {
                addSubview(view)
            } else {
                addSubview(view, positioned: .above, relativeTo: nil)
            }
            view.autoresizingMask = [.width, .height]
            view.frame = bounds
            view.isHidden = false
        } else if let removed = overlays.removeValue(forKey: id) {
            // **一定要拆離容器**：還原期間 `installed[id]` 已換成引擎，`sync` 不會處理 overlay，
            // 不拆就會留下孤兒 view 與它解碼了的圖。`installed` 記著的若是同一個也要清掉。
            if installed[id] === removed { installed[id] = nil }
            removed.removeFromSuperview()
        }
    }

    var overlayCount: Int { overlays.count }
    var overlayIDs: [UUID] { Array(overlays.keys) }
    func overlayView(for id: UUID) -> NSView? { overlays[id] }

    /// 分頁換了 surface 之後拆掉舊的 view。`show(tab:)` 只處理**前台**分頁，而休眠的一定是背景分頁。
    func sync(_ tabs: [TabModel]) {
        let overlayViews = Set(overlays.values.map(ObjectIdentifier.init))
        for tab in tabs {
            guard let view = installed[tab.id], view !== tab.surface.view else { continue }
            // overlay 正是要留在畫面上的東西。
            guard !overlayViews.contains(ObjectIdentifier(view)) else { continue }
            view.removeFromSuperview()
            installed[tab.id] = nil
        }
    }

    func prune(keeping ids: Set<UUID>) {
        for id in installed.keys where !ids.contains(id) {
            installed[id]?.removeFromSuperview()
            installed[id] = nil
        }
        for id in overlays.keys where !ids.contains(id) {
            overlays[id]?.removeFromSuperview()
            overlays[id] = nil
        }
    }

    func hideAll() {
        for view in installed.values {
            view.isHidden = true
        }
        for view in overlays.values {
            view.isHidden = true
        }
    }

    var installedCount: Int { installed.count }

    /// 診斷用：**實際**掛著幾個 view，包含 `installed` 與 `overlays` 都不再引用的孤兒。
    var subviewCount: Int { subviews.count }
}
