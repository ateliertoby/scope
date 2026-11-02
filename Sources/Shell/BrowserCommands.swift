import AppKit

/// 選單動作的實作。
///
/// 刻意用閉包而不是直接叫 `TabStore`：根 view 不應該知道 tab 是怎樣儲存的，
/// 它只負責「有人按了重新載入」→ 通知外面。
@MainActor
struct BrowserCommands {
    var newTab: () -> Void = {}
    var closeTab: () -> Void = {}
    var reopenClosedTab: () -> Void = {}
    var reload: () -> Void = {}
    var goBack: () -> Void = {}
    var goForward: () -> Void = {}
    var selectTab: (Int) -> Void = { _ in }
    var nextTab: () -> Void = {}
    var previousTab: () -> Void = {}
    var showPalette: () -> Void = {}
}

/// 選單灰顯所需的狀態。
///
/// 每次 tab 變更由 controller 重算一次，而不是在 `validateMenuItem` 裡查
/// `TabStore` —— 選單驗證會被高頻呼叫（每次開選單、每次按鍵），
/// 讓它只讀幾個 Bool 比拼裝整個 store 便宜。
@MainActor
struct BrowserCommandState {
    var canCloseTab = false
    var canReopenClosedTab = false
    var canReload = false
    var canGoBack = false
    var canGoForward = false
    var tabCount = 0
}
