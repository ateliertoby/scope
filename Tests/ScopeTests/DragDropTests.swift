import Foundation
import Testing

import Browser

/// C6：從 pasteboard 抽出來的「這次拖放要開甚麼」。
///
/// 這一層的全部價值在於**拒絕**：接受一個正常的網址很容易，難的是
/// 「拖一段文字過來不要開搜尋頁」、「拖 `javascript:` 過來不要執行」。
/// 每一條拒絕都寫在這裡，因為在 UI 上它只表現成「沒有反應」——
/// 而「沒有反應」與「壞了」在畫面上長得一樣。
@Suite("拖放的內容：要開哪一個網址")
struct DragPayloadTests {

    private func url(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            fatalError("測試網址寫錯了：\(string)")
        }
        return url
    }

    @Test("真 URL 優先於文字")
    func urlWins() {
        // Safari 拖一條連結時，pasteboard 上兩樣都有。
        let payload = DroppedPayload(url: url("https://example.com/a?b=1"),
                                     text: "Example — https://example.com/a?b=1")
        #expect(payload.navigableURL() == url("https://example.com/a?b=1"))
    }

    @Test("檔案（Finder 拖進來）")
    func fileURL() {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("a.html")
        #expect(DroppedPayload(fileURL: file, text: file.path).navigableURL() == file)
    }

    @Test("檔案也要過 scheme 白名單")
    func fileMustBeAccepted() {
        // 一個沒有路徑的 file:// 不是「一個檔案」，CEF 拿到會回空白頁。
        #expect(DroppedPayload(fileURL: URL(string: "file:///")!).navigableURL() == nil)
    }

    @Test("只有文字的拖放：本身是網址才算")
    func textThatIsAURL() {
        #expect(DroppedPayload(text: "example.com/x").navigableURL()
                == url("https://example.com/x"))
        #expect(DroppedPayload(text: "  https://example.com/y  ").navigableURL()
                == url("https://example.com/y"))
        #expect(DroppedPayload(text: "localhost:8080").navigableURL()
                == url("http://localhost:8080"))
    }

    @Test("文字不是網址就拒絕（不是搜尋）")
    func textThatIsNotAURL() {
        // 拖一段文字到分頁列就開搜尋頁，是那種「試過一次就再也不拖」的行為。
        #expect(DroppedPayload(text: "hello world").navigableURL() == nil)
        #expect(DroppedPayload(text: "hello").navigableURL() == nil)
        #expect(DroppedPayload(text: "   ").navigableURL() == nil)
        #expect(DroppedPayload().navigableURL() == nil)
    }

    @Test("危險的 scheme 一律拒絕")
    func dangerousSchemes() {
        #expect(DroppedPayload(url: url("javascript:alert(1)")).navigableURL() == nil)
        #expect(DroppedPayload(text: "javascript:alert(1)").navigableURL() == nil)
        #expect(DroppedPayload(text: "data:text/html,<b>x</b>").navigableURL() == nil)
        #expect(DroppedPayload(url: url("mailto:a@example.com")).navigableURL() == nil)
    }

    @Test("URL 被拒絕時，文字那條路仍然可以救它")
    func fallsBackToText() {
        // 有些 app 把連結放在 `public.url` 之外的型別，文字仍然是一條網址。
        let payload = DroppedPayload(url: url("javascript:alert(1)"),
                                     text: "https://example.com/ok")
        #expect(payload.navigableURL() == url("https://example.com/ok"))
    }
}

/// C6：拖出視窗的判定。
///
/// 這一組測試的重點是**三個不應該開新視窗的情況**。一個「拖出就開視窗」的
/// 實作會令正面測試全綠，只有這三條會紅。
@Suite("tab 拖出成新視窗")
struct TabDragOutTests {

    private let source = CGRect(x: 100, y: 100, width: 800, height: 600)
    private let other = CGRect(x: 1000, y: 100, width: 800, height: 600)
    private let page = URL(string: "https://example.com/a")!

    @Test("拖到所有視窗之外 → 新視窗")
    func outsideAllWindows() {
        let decision = TabDragOut.decide(screenPoint: CGPoint(x: 1900, y: 900),
                                         windowFrames: [source, other],
                                         url: page,
                                         dropAccepted: false,
                                         cancelled: false)
        #expect(decision == .newWindow(page))
    }

    @Test("放手在來源視窗內 → 不開")
    func insideSourceWindow() {
        let decision = TabDragOut.decide(screenPoint: CGPoint(x: 500, y: 400),
                                         windowFrames: [source, other],
                                         url: page,
                                         dropAccepted: false,
                                         cancelled: false)
        #expect(decision == .ignore("放手在視窗內"))
    }

    @Test("放手在**另一個** Scope 視窗內 → 不開")
    func insideOtherWindow() {
        // 少了這條，「由 A 視窗拖到 B 視窗」會開出第三個視窗，
        // 而畫面上看起來像「分頁被複製了兩次」。
        let decision = TabDragOut.decide(screenPoint: CGPoint(x: 1200, y: 400),
                                         windowFrames: [source, other],
                                         url: page,
                                         dropAccepted: false,
                                         cancelled: false)
        #expect(decision == .ignore("放手在視窗內"))
    }

    @Test("邊界有容差（貼著視窗邊放手仍然算視窗內）")
    func slopAroundEdges() {
        let justOutside = CGPoint(x: source.maxX + TabDragOut.windowSlop - 1, y: 400)
        let decision = TabDragOut.decide(screenPoint: justOutside,
                                         windowFrames: [source],
                                         url: page,
                                         dropAccepted: false,
                                         cancelled: false)
        #expect(decision == .ignore("放手在視窗內"))
    }

    @Test("取消（ESC）→ 不開")
    func cancelled() {
        let decision = TabDragOut.decide(screenPoint: CGPoint(x: 1900, y: 900),
                                         windowFrames: [source],
                                         url: page,
                                         dropAccepted: false,
                                         cancelled: true)
        #expect(decision == .ignore("取消拖曳（ESC）"))
    }

    @Test("分頁排序已經接受了這一下 → 不開")
    func acceptedElsewhere() {
        let decision = TabDragOut.decide(screenPoint: CGPoint(x: 1900, y: 900),
                                         windowFrames: [source],
                                         url: page,
                                         dropAccepted: true,
                                         cancelled: false)
        #expect(decision == .ignore("拖放已被接受（分頁排序）"))
    }

    @Test("沒有可開啟的網址 → 不開")
    func noURL() {
        #expect(TabDragOut.decide(screenPoint: CGPoint(x: 1900, y: 900),
                                  windowFrames: [source],
                                  url: nil,
                                  dropAccepted: false,
                                  cancelled: false) == .ignore("沒有可開啟的網址"))
        // about:blank 是新分頁的內部表示，不是「一個可以搬去新視窗的頁」。
        #expect(TabDragOut.decide(screenPoint: CGPoint(x: 1900, y: 900),
                                  windowFrames: [source],
                                  url: URL(string: "about:blank"),
                                  dropAccepted: false,
                                  cancelled: false) == .ignore("沒有可開啟的網址"))
    }
}
