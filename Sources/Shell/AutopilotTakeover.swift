import AppKit
import Browser

/// 人類即時 Takeover 的判斷（M5 M1）。
///
/// 前景分頁是 `autopilot` 時，人類「一碰畫面」就把駕駛權拿回來：
///
/// - `Esc`（無修飾鍵）：緊急煞車。切回 `manual` 並**吃掉**這一下 ——
///   它的意思就是「停」，不應該再傳給頁面或網址欄。
/// - 在**內容區**按下滑鼠（左鍵或右鍵）：切回 `manual`，事件照常傳下去，
///   使用者那一下點擊依然生效（像握住方向盤，不是先放手再握）。
///   工具列（包括 Handover 切換鈕）與分頁列不在內容區，所以不會觸發。
/// - 鍵盤焦點在頁面裡時打字：切回 `manual`，按鍵照常傳下去。
///   帶 ⌘ 的是選單快捷鍵（⌘T、⌘W……），不是「在頁面打字」，不算。
///
/// `fsd` 分頁相反：內容區的點擊／捲動／打字一律吃掉（不到頁面、不打斷 Agent），
/// 要在 `FSDTakeoverGate` 的時限內連按兩下 `Esc`（或工具列按鈕）才接管。
///
/// 判斷本身是純函數（可以不開視窗就測）；「點在哪裡」「焦點在哪裡」由
/// `BrowserWindowController.handleUserInputTakeover` 用真的視圖樹算好再傳進來。
/// Agent 在 M2 的合成輸入走 CEF 的 `SendMouseClickEvent`／`SendKeyEvent`，
/// 不經 `NSApplication.sendEvent`，所以不會被誤判成人類。
@MainActor
enum AutopilotTakeover {

    enum Decision: Equatable {
        /// 不關事。
        case ignore
        /// FSD：吃掉人類的誤觸，不接管。
        case swallow
        /// FSD：第一下 `Esc`。吃掉，等第二下確認。
        case armTakeover
        /// 切回 `manual`；`consume == true` 時這個事件不再派發。
        case takeover(consume: Bool)
    }

    nonisolated static let escapeKeyCode: UInt16 = 53

    /// 只看事件本身的特徵（型別、鍵碼、修飾鍵、是否長按重複）與兩個位置判斷。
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
                    // 長按 Esc 的自動重複不算第二下：否則一下誤按住就接管了。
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

    /// 這一下滑鼠按在 `content` 裡面（以視窗真正會收到這一下的那個 view 為準）。
    ///
    /// 用 `hitTest` 而不是單純比 frame：網址欄的歷史候補等浮層會蓋在內容區上面，
    /// 點那些浮層不是「碰頁面」。
    static func isClick(_ event: NSEvent, inside content: NSView) -> Bool {
        guard let window = event.window, window === content.window,
              let root = window.contentView else { return false }
        // `hitTest` 收的是 superview 座標；contentView 的 superview 就是視窗座標。
        guard let hit = root.hitTest(event.locationInWindow) else { return false }
        return hit === content || hit.isDescendant(of: content)
    }

    /// 鍵盤焦點在 `content` 裡（頁面本身）。
    static func isFocus(in window: NSWindow?, inside content: NSView) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === content || responder.isDescendant(of: content)
    }
}
