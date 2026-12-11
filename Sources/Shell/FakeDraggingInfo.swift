import AppKit

/// 假的 `NSDraggingInfo`，用來驗我們的放置目標接受或拒絕哪些 pasteboard。
/// 驗不到 AppKit 會不會把真的拖放送到這個 view，也驗不到 Chromium 那一層。
/// `@MainActor`：協定的成員在 macOS SDK 裡是 main actor isolated。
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
