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

    /// 「還原中蓋在最上面」的那一層（M3 C4）。
    ///
    /// 為甚麼要有這一層：還原的次序是「先 snapshot、後引擎」（D7）。引擎的
    /// view 一定要**真的掛在視窗裡**才會有第一幀（掛在容器外面它就是一個
    /// 沒有視窗的 NSView，CEF 不會為它合成任何東西），但它在載入完成之前
    /// 是一片白。所以引擎照樣掛進去，snapshot 的 view 疊在它上面；載入完成
    /// 之後把 overlay 拿掉，使用者才見到換過去。
    ///
    /// 若只做「換 surface」而不做這一層，使用者見到的是 100–500ms 的白畫面
    /// —— 那正是 D7 說「切回去比唔切回去更差」的那個情況。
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
            // 同一個分頁換了 surface（會話恢復：休眠 → 真引擎）時，舊的 view
            // **一定要移除**。只把新的加上去會令舊的留在 superview 裡 ——
            // 它不再參與 layout，但會蓋在新的 view 之上或之下，症狀是
            // 「頁面載入了，但畫面仍然顯示上一個東西」。這一條在 C4 之前
            // 不可能發生（surface 從來不換），所以之前沒有人發現。
            // 舊的 view 若是 overlay，**不可以拆**：它正是現在要顯示的東西。
            if let previous = installed[tab.id], previous !== target, previous !== overlay {
                previous.removeFromSuperview()
            }
            installed[tab.id] = target
            addSubview(target)
            target.autoresizingMask = [.width, .height]
        }

        if let overlay {
            // 一定放在最上：`addSubview` 對已經在裡面的 view 等於「移到最上」，
            // 但 `installed` 那一輪可能剛剛把引擎加上去（在它之上）。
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

    /// 把一個**背景**分頁的 surface 隱藏地掛進容器（M5 M1：Agent 的背景 Autopilot 分頁）。
    ///
    /// 為甚麼要掛：CEF 的 browser 要等 view 進了視窗（`viewDidMoveToWindow`）
    /// 才會 `CreateBrowser`。不掛的話背景分頁一直沒有引擎，Agent 讀到的只會是
    /// 「頁面讀不到」。`isHidden = true` 令它不蓋住人類正在看的前景分頁；
    /// 之後切過去時 `show(tab:)` 見到 `installed` 已經是它，只會把它顯示出來。
    func installHidden(tab: TabModel) {
        let target = tab.surface.view
        guard installed[tab.id] !== target else { return }
        if let previous = installed[tab.id], previous !== overlays[tab.id] {
            previous.removeFromSuperview()
        }
        // 先隱藏再加入：加入的那一刻不可以有一幀蓋在前景分頁上。
        target.isHidden = true
        target.autoresizingMask = [.width, .height]
        target.frame = bounds
        addSubview(target)
        installed[tab.id] = target
    }

    /// 蓋上／收起「還原中」的那一層。`nil` = 收起。
    ///
    /// 收起時若 overlay 就是 `installed` 記著的那個 view，順便把它拆掉 ——
    /// 否則 `sync` 要到下一次 store 通知才會清，而那段時間它仍然在視窗裡
    /// （`isHidden` 是 false），看起來就像「還原沒有發生」。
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
            // **一定要拆離容器。**
            //
            // 之前只在 `installed[id] === removed` 才拆，理由是「不是
            // `installed` 的那一個不是我們掛上去的，`sync` 會處理」。但
            // `sync` 只看 `installed`，而還原期間 `installed[id]` 已經被
            // `show` 換成**引擎** —— 於是那一層永遠留在容器裡：一個孤兒
            // view，連同它解碼了的那張 14MB 圖。
            //
            // 實測（C8，`SCOPE_HIB_TEST=wake`）：十次還原之後主進程
            // **+450.4MB**（每次 +45MB）、容器 view 1 → 21。30 分鐘的
            // 休眠循環 soak 主進程由 139.7MB 升到 838.4MB，而 soak 的
            // 判定（峰值對基線）照樣 PASS —— 它看不到這件事。
            //
            // 若 `installed` 記著的正是這一個，也要清掉，否則 `show` 會
            // 以為它仍然掛著而不重新加。
            if installed[id] === removed { installed[id] = nil }
            removed.removeFromSuperview()
        }
    }

    /// 診斷用：現在有幾層 overlay（還原中）。
    var overlayCount: Int { overlays.count }
    var overlayIDs: [UUID] { Array(overlays.keys) }
    func overlayView(for id: UUID) -> NSView? { overlays[id] }

    /// 分頁換了 surface（休眠／喚醒）之後，把舊的 view 拆掉。
    ///
    /// **為甚麼不能只靠 `show(tab:)`**：那條路只在**前台**那一個分頁上跑，
    /// 而休眠的對象一定是背景分頁 —— 它的舊 view（關掉的 CEF 視圖）會一直
    /// 掛在容器裡，連同整個 surface 物件。休眠的目的正是把資源還回去，
    /// 留著一個已關閉引擎的視圖與目標相反，而且它會令「休眠之後少了幾多 MB」
    /// 這個數字偏低。
    func sync(_ tabs: [TabModel]) {
        let overlayViews = Set(overlays.values.map(ObjectIdentifier.init))
        for tab in tabs {
            guard let view = installed[tab.id], view !== tab.surface.view else { continue }
            // overlay 那一層與 `surface.view` 不同（它就是舊的 snapshot），
            // 但它正是我們要留在畫面上的東西。
            guard !overlayViews.contains(ObjectIdentifier(view)) else { continue }
            view.removeFromSuperview()
            installed[tab.id] = nil
        }
    }

    /// 移除已關閉 tab 的 view，避免記憶體累積。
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

    /// 診斷用：目前已掛載的 surface 數量。
    var installedCount: Int { installed.count }

    /// 診斷用：容器**實際**掛著幾個 view。
    ///
    /// 與 `installedCount + overlayCount` 的分別就是「孤兒」：掛在容器裡、
    /// 但 `installed` 與 `overlays` 都不再引用它的 view。C8 的 30 分鐘 soak
    /// 靠主進程記憶體（30 分鐘 +700MB）發現了這個，這一格是把它變成
    /// 一條斷言的工具 —— 記憶體漲了但沒有計數器，就只能猜。
    var subviewCount: Int { subviews.count }
}
