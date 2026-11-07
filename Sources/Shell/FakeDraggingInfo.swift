import AppKit

/// 一個假的拖放（`NSDraggingInfo` 是**協定**，所以可以自己實作）。
///
/// 為甚麼需要它：真拖放要有一個真的滑鼠按住、跨視窗移動、放手 —— 這在
/// 自動化裡做不到（沒有人拿著滑鼠）。但「我們的放置目標會不會接受這個
/// pasteboard」是**我們的程式碼**，可以逐條斷言。
///
/// 它驗得到與驗不到的分別要講清楚：
/// - **驗得到**：分頁列有沒有登記那些型別、`draggingEntered` 回甚麼、
///   `performDragOperation` 有沒有真的動手、拒絕時有沒有留下紀錄。
/// - **驗不到**：AppKit 會不會把一次真的拖放送到這個 view。那一層由
///   「`registeredDraggedTypes` 有登記」與真機手動各驗一半。
///
/// CEF 那一層（把檔案拖到頁面的 `<input type=file>`）**完全不在這條路上**：
/// 拖放目標是 Chromium 自己的 `WebContentsViewCocoa`，我們只驗它真的登記了
/// `public.file-url`（見 `DragDiagnostics`），不假裝自己測過 Chromium。
///
/// `@MainActor`：協定的成員（例如 `draggingPasteboard`）在 macOS SDK 裡是
/// main actor isolated，`init` 要寫那幾個屬性，所以整個型別留在主執行緒 ——
/// 拖放本來就只在主執行緒發生。
@MainActor
final class FakeDraggingInfo: NSObject, NSDraggingInfo {

    let draggingPasteboard: NSPasteboard
    let draggingLocation: NSPoint
    let draggingSourceOperationMask: NSDragOperation
    let source: Any?

    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(pasteboard: NSPasteboard,
         location: NSPoint,
         source: Any? = nil,
         operationMask: NSDragOperation = .copy) {
        self.draggingPasteboard = pasteboard
        self.draggingLocation = location
        self.source = source
        self.draggingSourceOperationMask = operationMask
        super.init()
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggedImageLocation: NSPoint { draggingLocation }
    @available(macOS, deprecated: 10.13)
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}

    /// Chromium 的 `WebContentsViewCocoa` 會用這個方法逐項讀 drag contents。
    /// 我們的實作只把 pasteboard 上讀得回來的東西包成 `NSDraggingItem`；
    /// 對 CEF 那一層的驗證不依賴它（我們不假裝測過引擎）。
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions,
                                for view: NSView?,
                                classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        let objects = draggingPasteboard.readObjects(forClasses: classes, options: searchOptions) ?? []
        var stop = ObjCBool(false)
        for (index, object) in objects.enumerated() {
            guard let writer = object as? NSPasteboardWriting else { continue }
            block(NSDraggingItem(pasteboardWriter: writer), index, &stop)
            if stop.boolValue { return }
        }
    }
}
