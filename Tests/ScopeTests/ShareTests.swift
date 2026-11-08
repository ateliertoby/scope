import Foundation
import Testing

import Browser

/// C7：分享面板要放什麼、服務交來的文字要開哪一個網址。
///
/// 這兩件事都是純值運算，所以可以在這裡逐條釘死；app 層的驗收台
/// （`SCOPE_SHARE_TEST`）只驗「接線」與「畫面上有東西」。
struct SharePayloadTests {

    private let page = URL(string: "https://example.com/a?b=1")!

    @Test("沒有分頁時不可以分享")
    func nilURL() {
        #expect(!SharePayload.canShare(url: nil))
    }

    @Test("about:blank 不可以分享")
    func blank() {
        #expect(!SharePayload.canShare(url: URL(string: "about:blank")!))
    }

    @Test("javascript: 不可以分享（不是一個頁面）")
    func script() {
        #expect(!SharePayload.canShare(url: URL(string: "javascript:alert(1)")!))
    }

    @Test("http／https／file 可以分享")
    func shareable() {
        #expect(SharePayload.canShare(url: page))
        #expect(SharePayload.canShare(url: URL(string: "http://example.com/")!))
        #expect(SharePayload.canShare(url: URL(fileURLWithPath: "/tmp/a.html")))
    }

    @Test("標題是空字串 → 只放網址")
    func emptyTitle() {
        #expect(SharePayload.items(url: page, title: "") == [.url(page)])
    }

    @Test("標題只有空白 → 當成沒有標題")
    func whitespaceTitle() {
        #expect(SharePayload.items(url: page, title: "  \n\t ") == [.url(page)])
    }

    @Test("標題與網址相同 → 不重複放")
    func titleEqualsURL() {
        #expect(SharePayload.items(url: page, title: page.absoluteString) == [.url(page)])
    }

    @Test("正常標題 → 網址在前、標題在後")
    func title() {
        #expect(SharePayload.items(url: page, title: "Example") == [.url(page), .text("Example")])
    }

    @Test("標題前後的空白會去掉（不然選單／郵件主旨會多一格）")
    func trimsTitle() {
        #expect(SharePayload.items(url: page, title: "  Example \n") == [.url(page), .text("Example")])
    }
}

struct ServiceURLsTests {

    @Test("一條網址")
    func single() {
        #expect(ServiceURLs.extract(from: ["https://example.com/a"]) == [URL(string: "https://example.com/a")!])
    }

    @Test("像網址的文字會補上 https（與網址欄同一條規則）")
    func bareHost() {
        #expect(ServiceURLs.extract(from: ["example.com/x"]) == [URL(string: "https://example.com/x")!])
    }

    @Test("javascript: 被拒絕")
    func script() {
        #expect(ServiceURLs.extract(from: ["javascript:alert(1)"]).isEmpty)
    }

    @Test("一段普通文字被拒絕（服務不是搜尋框）")
    func prose() {
        #expect(ServiceURLs.extract(from: ["這是一段文字，不是網址"]).isEmpty)
    }

    @Test("多行 → 多條，次序保留")
    func multiple() {
        #expect(ServiceURLs.extract(from: ["https://a.example/1\nhttps://a.example/2"])
                == [URL(string: "https://a.example/1")!, URL(string: "https://a.example/2")!])
    }

    @Test("重複的網址只留一個")
    func dedupe() {
        #expect(ServiceURLs.extract(from: ["https://a.example/1", "https://a.example/1"]).count == 1)
    }

    @Test("空白與空字串被跳過")
    func blanks() {
        #expect(ServiceURLs.extract(from: ["", "   ", "\n"]).isEmpty)
    }

    @Test("垃圾與網址混在一起 → 只開網址")
    func mixed() {
        #expect(ServiceURLs.extract(from: ["hello", "https://a.example/x", "world"])
                == [URL(string: "https://a.example/x")!])
    }

    @Test("file: 網址可以開")
    func file() {
        #expect(ServiceURLs.extract(from: ["file:///tmp/x.html"]) == [URL(string: "file:///tmp/x.html")!])
    }

    @Test("超過上限就停（選取一整份清單不應該開幾百個 renderer）")
    func cap() {
        let lines = (1...25).map { "https://a.example/\($0)" }
        #expect(ServiceURLs.extract(from: lines).count == ServiceURLs.maxURLs)
    }

    @Test("上限是最後一批之前就停，不是先全部解析再截")
    func capKeepsOrder() {
        let lines = (1...25).map { "https://a.example/\($0)" }
        let urls = ServiceURLs.extract(from: lines)
        #expect(urls.first == URL(string: "https://a.example/1")!)
        #expect(urls.last == URL(string: "https://a.example/\(ServiceURLs.maxURLs)")!)
    }
}
