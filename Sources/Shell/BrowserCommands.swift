import AppKit

/// 選單動作的實作；用閉包，view 不需要認識 `TabStore`。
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

/// 選單灰顯狀態。tab 變更時重算一次，因為 `validateMenuItem` 會被高頻呼叫。
@MainActor
struct BrowserCommandState {
    var canCloseTab = false
    var canReopenClosedTab = false
    var canReload = false
    var canGoBack = false
    var canGoForward = false
    var tabCount = 0
}
