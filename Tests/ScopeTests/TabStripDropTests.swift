import AppKit
import Browser
import Content
import Testing

@testable import Shell

/// C6：分頁列作為放置目標。
///
/// 用真的 `TabStripView` + 假的 `NSDraggingInfo`（協定，可以自己實作）。
/// 驗得到的是**我們的程式碼**：接受哪些型別、拒絕時有沒有記下原因、
/// 內部排序有沒有被外部拖放擠掉。驗不到的是「AppKit 會不會把一次真的
/// 拖放送到這個 view」—— 那一半靠 `registeredDraggedTypes` 有登記，
/// 以及真機手動。
@MainActor
@Suite("分頁列的拖放")
struct TabStripDropTests {

    private func makeStrip(count: Int) -> (strip: TabStripView, ids: [UUID]) {
        let strip = TabStripView()
        strip.frame = NSRect(x: 0, y: 0, width: 600, height: TabStripView.height)
        let models = (0..<count).map { index in
            TabModel(url: URL(string: "https://example.com/\(index)")!, surface: FakeSurface())
        }
        strip.reload(tabs: models, activeID: models.first?.id)
        strip.layout()
        return (strip, models.map(\.id))
    }

    private func pasteboard(_ build: (NSPasteboard) -> Void) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("app.scope.test.\(UUID().uuidString)"))
        board.clearContents()
        build(board)
        return board
    }

    @Test("登記了外部拖放的型別（AppKit 才送得進來）")
    func registeredTypes() {
        let strip = TabStripView()
        let types = Set(strip.registeredDraggedTypes.map(\.rawValue))
        #expect(types.contains(NSPasteboard.PasteboardType.URL.rawValue))
        #expect(types.contains(NSPasteboard.PasteboardType.fileURL.rawValue))
        #expect(types.contains(NSPasteboard.PasteboardType.string.rawValue))
        #expect(types.contains(NSPasteboard.PasteboardType("app.scope.tab").rawValue))
    }

    @Test("拖一條網址進來 → 開分頁")
    func externalURLAccepted() {
        let (strip, _) = makeStrip(count: 2)
        var opened: [URL] = []
        strip.onOpenDroppedURLs = { opened = $0 }

        let board = pasteboard { $0.setString("https://example.com/dropped", forType: .URL) }
        let info = FakeDraggingInfo(pasteboard: board,
                                    location: NSPoint(x: 300, y: 18))
        #expect(strip.draggingEntered(info) == .copy)
        #expect(strip.prepareForDragOperation(info))
        #expect(strip.performDragOperation(info))
        #expect(opened.map(\.absoluteString) == ["https://example.com/dropped"])
        #expect(strip.lastDropRejection == nil)
    }

    @Test("拖一個檔案進來 → 開分頁")
    func externalFileAccepted() {
        let (strip, _) = makeStrip(count: 1)
        var opened: [URL] = []
        strip.onOpenDroppedURLs = { opened = $0 }

        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("x.html")
        let board = pasteboard {
            $0.setString(file.absoluteString, forType: .fileURL)
            $0.setString(file.path, forType: .string)
        }
        let info = FakeDraggingInfo(pasteboard: board, location: NSPoint(x: 100, y: 18))
        #expect(strip.draggingEntered(info) == .copy)
        #expect(strip.performDragOperation(info))
        #expect(opened == [file])
    }

    @Test("拖一段普通文字進來 → 拒絕，並記下原因")
    func plainTextRefused() {
        let (strip, _) = makeStrip(count: 2)
        var opened: [URL] = []
        strip.onOpenDroppedURLs = { opened = $0 }

        let board = pasteboard { $0.setString("hello world", forType: .string) }
        let info = FakeDraggingInfo(pasteboard: board, location: NSPoint(x: 300, y: 18))
        #expect(strip.draggingEntered(info) == [])
        #expect(strip.prepareForDragOperation(info) == false)
        #expect(strip.performDragOperation(info) == false)
        #expect(opened.isEmpty)
        #expect(strip.lastDropRejection != nil)
    }

    @Test("拖 `javascript:` 進來 → 拒絕")
    func javascriptRefused() {
        let (strip, _) = makeStrip(count: 1)
        var opened: [URL] = []
        strip.onOpenDroppedURLs = { opened = $0 }

        let board = pasteboard { $0.setString("javascript:alert(1)", forType: .string) }
        let info = FakeDraggingInfo(pasteboard: board, location: NSPoint(x: 100, y: 18))
        #expect(strip.draggingEntered(info) == [])
        #expect(strip.performDragOperation(info) == false)
        #expect(opened.isEmpty)
    }

    @Test("分頁排序（自己人之間）仍然有效 —— C6 不可以弄壞它")
    func internalReorderStillWorks() {
        let (strip, ids) = makeStrip(count: 3)
        var moved: [(UUID, Int)] = []
        strip.onMove = { moved.append(($0, $1)) }
        var opened: [URL] = []
        strip.onOpenDroppedURLs = { opened = $0 }

        // 拖第一個分頁到最後（游標在所有中線右邊 → 插入位置 = count）。
        let board = pasteboard { $0.setString(ids[0].uuidString, forType: NSPasteboard.PasteboardType("app.scope.tab")) }
        let info = FakeDraggingInfo(pasteboard: board,
                                    location: NSPoint(x: 595, y: 18),
                                    source: TabStripView())
        #expect(strip.draggingEntered(info) == .move)
        #expect(strip.performDragOperation(info))
        #expect(moved.count == 1)
        #expect(moved.first?.0 == ids[0])
        #expect(moved.first?.1 == 2)
        // 內部拖放不應該被當成「開新分頁」。
        #expect(opened.isEmpty)
    }
}
