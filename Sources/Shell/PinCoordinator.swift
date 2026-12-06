import AppKit
import Browser
import Content

/// M4 M3：瀏覽器原生「指／框」批註（`⌥⇧I`）的協調者。
///
/// 三條路都經過這裡：
/// 1. 使用者 `⌥⇧I` → `togglePinMode` 注入／移除 overlay（`PinOverlayScript`）
/// 2. overlay 的 `SCOPE:PIN:<json>` → `handlePinEvent` → 真實像素截圖 → `PinStore`
///    → `syncOverlay` 把 overlay 叫回來並畫上新標記
/// 3. Agent 的 `PATCH /pins/:id` → `updatePin` → `PinStore` + 同步所有開著批註模式的分頁
///
/// **全 app 只有一個**（`shared`）：pin 的編號跨視窗唯一，而 Agent 的 `PATCH`
/// 要能更新任何一個視窗裡的分頁。
///
/// **頁面可以偽造 `SCOPE:PIN:`**（它自己就能 `console.log`）。所以只收：
/// 該 surface 目前開著批註模式、且帶著這一次開啟時發的 `nonce`。導航開始即失效。
@MainActor
final class PinCoordinator {

    static let shared = PinCoordinator(store: PinStore(root: PinCoordinator.resolveRoot()))

    /// `SCOPE_PINS_PATH` 可以改預設位置（測試、診斷用）。
    static func resolveRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let raw = environment["SCOPE_PINS_PATH"], !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        }
        return PinStore.defaultRoot
    }

    /// overlay 送出之後、截圖之前多等一下：兩個 rAF 保證**頁面**已經畫了沒有 overlay
    /// 的那一格，但那一格交到視窗伺服器還要一點時間。
    static let captureDelay: TimeInterval = 0.06

    let store: PinStore

    private struct Session {
        weak var surface: (any ContentSurface)?
        let nonce: String
    }

    /// 有分頁進入／離開批註模式（工具列的按鈕據此亮／熄）。
    static let didChangeNotification = Notification.Name("app.scope.pinModeDidChange")

    private var sessions: [ObjectIdentifier: Session] = [:] {
        didSet {
            // 只在「哪些分頁開著」變了才通知（換 nonce 不算）。延後一輪：
            // 收到通知的一方會呼叫 `isActive`，而它本身會 `prune()` 改寫 sessions。
            guard Set(oldValue.keys) != Set(sessions.keys) else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
        }
    }

    init(store: PinStore) {
        self.store = store
    }

    // MARK: - 狀態

    func isActive(_ surface: any ContentSurface) -> Bool {
        prune()
        return sessions[ObjectIdentifier(surface)] != nil
    }

    private func prune() {
        sessions = sessions.filter { $0.value.surface != nil }
    }

    private static func makeNonce() -> String {
        (try? BridgeToken.generate()).map { String($0.prefix(32)) } ?? UUID().uuidString
    }

    // MARK: - 開／關

    /// `⌥⇧I`／選單「批註模式（指／框）」。休眠中的分頁沒有 JS，直接響一聲。
    func togglePinMode(for surface: any ContentSurface, in window: NSWindow?) {
        guard !(surface is any DormantSurface), let url = surface.currentURL else {
            NSSound.beep()
            return
        }
        let key = ObjectIdentifier(surface)
        // 先換 nonce 再注入：overlay 一掛上就可能送訊息，那時 nonce 一定要已經在。
        let nonce = Self.makeNonce()
        let wasActive = sessions[key] != nil
        sessions[key] = Session(surface: surface, nonce: nonce)

        let badges = PinOverlayScript.badgesJSON(pagePins(for: url.absoluteString))
        let expression = PinOverlayScript.toggleExpression(existingPinsJSON: badges, nonce: nonce)
        surface.evaluateJavaScript(expression, timeout: 1.5) { [weak self, weak surface] result in
            guard let self, let surface else { return }
            switch result {
            case "on":
                break
            case "off":
                self.sessions[ObjectIdentifier(surface)] = nil
            default:
                // 頁面還沒就緒／逾時：回到原狀（不留一個沒有 overlay 的 session）。
                self.sessions[ObjectIdentifier(surface)] = nil
                if !wasActive { NSSound.beep() }
                NSLog("[pins] 批註模式切換失敗（%@）", result ?? "nil")
            }
        }
    }

    /// 導航開始：舊頁面的 overlay 已經不在，舊 nonce 不能再收。
    func navigationStarted(_ surface: any ContentSurface) {
        sessions[ObjectIdentifier(surface)] = nil
    }

    // MARK: - 頁面 → Scope

    private struct Envelope: Decodable {
        let type: String?
        let nonce: String?
    }

    func handlePinEvent(from surface: any ContentSurface, payload: String) {
        let key = ObjectIdentifier(surface)
        guard let session = sessions[key],
              payload.utf8.count <= PinDraft.maxPayloadBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(payload.utf8)),
              let nonce = envelope.nonce,
              BridgeToken.constantTimeEquals(nonce, session.nonce)
        else {
            NSLog("[pins] 忽略不屬於目前批註模式的 SCOPE:PIN: 訊息")
            return
        }

        switch envelope.type {
        case "close":
            sessions[key] = nil
        case "create":
            let draft: PinDraft
            do {
                draft = try PinDraft.decode(payload)
            } catch {
                NSLog("[pins] pin 草稿無效：%@", String(describing: error))
                syncOverlay(on: surface, toast: "批註格式唔啱，冇儲存")
                return
            }
            // 等那一格真的上了視窗才拍。
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureDelay) { [weak self, weak surface] in
                MainActor.assumeIsolated {
                    guard let self, let surface else { return }
                    self.create(draft, from: surface)
                }
            }
        default:
            break
        }
    }

    private func create(_ draft: PinDraft, from surface: any ContentSurface) {
        var draft = draft
        // 網址以 Scope 知道的為準（頁面說的只當後備）。
        if let url = surface.currentURL?.absoluteString, !url.isEmpty { draft.url = url }
        let png = screenshotPNG(for: draft, on: surface)
        do {
            let pin = try store.create(draft: draft, screenshotPNG: png)
            NSLog("[pins] %@（%@）%@", pin.id, pin.kind.rawValue, png == nil ? "（無截圖）" : "")
            syncOverlay(on: surface, toast: "已記錄 \(pin.id)" + (png == nil ? "（冇截圖）" : ""))
        } catch {
            NSLog("[pins] 儲存失敗：%@", String(describing: error))
            syncOverlay(on: surface, toast: "儲存失敗：\(error)")
        }
    }

    /// 由 Scope 視窗的真實像素裁出那一塊（不需要螢幕錄製權限）。拍不到回 nil。
    private func screenshotPNG(for draft: PinDraft, on surface: any ContentSurface) -> Data? {
        let view = surface.view
        guard let window = view.window, window.isVisible, !window.isMiniaturized,
              !view.isHiddenOrHasHiddenAncestor,
              let rect = draft.cropRect
        else { return nil }
        let viewport: CGSize
        if let w = draft.viewportW, let h = draft.viewportH, w > 0, h > 0, w.isFinite, h.isFinite {
            viewport = CGSize(width: w, height: h)
        } else {
            viewport = view.bounds.size
        }
        guard let image = SnapshotCapture.captureCrop(
            window: window, content: view,
            cssRect: CGRect(x: rect.x, y: rect.y, width: rect.w, height: rect.h),
            viewportSize: viewport)
        else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    // MARK: - Scope → 頁面

    private func pagePins(for url: String) -> [PinEntry] {
        PinOverlayScript.pins(store.list(), forPage: url)
    }

    /// 把 overlay 叫回來（截圖時藏起來了）並重畫這一頁的標記。
    func syncOverlay(on surface: any ContentSurface, toast: String? = nil) {
        guard let url = surface.currentURL?.absoluteString else { return }
        let json = PinOverlayScript.badgesJSON(pagePins(for: url))
        surface.evaluateJavaScript(PinOverlayScript.syncExpression(pinsJSON: json, toast: toast),
                                   timeout: 1.5) { _ in }
    }

    // MARK: - Agent（bridge）

    func list(status: PinStatus?, url: String?) -> [PinEntry] {
        store.list(status: status, url: url)
    }

    func screenshotData(for id: String) -> Data? {
        store.screenshotData(for: id)
    }

    /// `PATCH /pins/:id`：寫檔，再推給所有開著批註模式、而且是同一頁的分頁。
    func updatePin(id: String, status: PinStatus?, note: String?) throws -> PinEntry? {
        guard let pin = try store.update(id: id, status: status, note: note) else { return nil }
        prune()
        let page = PinStore.stripFragment(pin.url)
        for session in sessions.values {
            guard let surface = session.surface,
                  let url = surface.currentURL?.absoluteString,
                  PinStore.stripFragment(url) == page
            else { continue }
            let toast = "\(pin.id) → \(pin.status.rawValue)"
            syncOverlay(on: surface, toast: toast)
        }
        return pin
    }
}
