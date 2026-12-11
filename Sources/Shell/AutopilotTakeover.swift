import AppKit
import Browser

/// 人類即時 Takeover 的判斷（純函數；位置與焦點由 `handleUserInputTakeover` 算好傳入）。
///
/// - `autopilot`：`Esc` 切回 `manual` 並**吃掉**；在內容區點擊／捲動／打字也切回，但事件照常傳下去。
///   帶 ⌘ 的按鍵是選單快捷鍵，不算。
/// - `fsd`：內容區的點擊／捲動／打字一律吃掉，要在 `FSDTakeoverGate` 時限內連按兩下 `Esc`（或工具列按鈕）才接管。
///
/// Agent 的合成輸入不經 `NSApplication.sendEvent`，不會被誤判成人類。
@MainActor
enum AutopilotTakeover {

    enum Decision: Equatable {
        case ignore
        /// FSD：吃掉人類的誤觸，不接管。
        case swallow
        /// FSD：第一下 `Esc`，吃掉並等第二下確認。
        case armTakeover
        /// `consume == true` 時這個事件不再派發。
        case takeover(consume: Bool)
    }

    nonisolated static let escapeKeyCode: UInt16 = 53

    nonisolated static func decide(type: NSEvent.EventType,
                                   keyCode: UInt16,
                                   modifiers: NSEvent.ModifierFlags,
                                   isRepeat: Bool = false,
                                   control: TabControl,
                                   clickInContent: Bool,
                                   focusInContent: Bool,
                                   fsdTakeoverArmed: Bool = false) -> Decision {
        guard control.isAgentControlled else { return .ignore }
        let isFSD = control == .fsd
        let significant = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        switch type {
        case .keyDown:
            if keyCode == escapeKeyCode, significant.isEmpty {
                if isFSD {
                    // 長按 Esc 的自動重複不算第二下。
                    if isRepeat { return .swallow }
                    return fsdTakeoverArmed ? .takeover(consume: true) : .armTakeover
                }
                return .takeover(consume: true)
            }
            guard focusInContent, !significant.contains(.command) else { return .ignore }
            return isFSD ? .swallow : .takeover(consume: false)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            guard clickInContent else { return .ignore }
            return isFSD ? .swallow : .takeover(consume: false)
        default:
            return .ignore
        }
    }

    /// 用 `hitTest` 而不是比 frame：候補清單等浮層蓋在內容區上面，點它們不算碰頁面。
    static func isClick(_ event: NSEvent, inside content: NSView) -> Bool {
        guard let window = event.window, window === content.window,
              let root = window.contentView else { return false }
        // `hitTest` 收 superview 座標；contentView 的 superview 座標就是視窗座標。
        guard let hit = root.hitTest(event.locationInWindow) else { return false }
        return hit === content || hit.isDescendant(of: content)
    }

    static func isFocus(in window: NSWindow?, inside content: NSView) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === content || responder.isDescendant(of: content)
    }
}
