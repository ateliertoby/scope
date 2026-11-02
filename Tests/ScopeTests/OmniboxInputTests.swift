import Foundation
import Testing
@testable import Browser

/// 網址欄解析的行為鎖定。
///
/// 這一組測試的價值在於：`https://hello` 這種「看起來合理但一定失敗」的結果，
/// 人手試很難發現（錯誤頁長得跟網絡問題一樣）。
@Suite("網址欄解析")
struct OmniboxInputTests {

    @Test func bareDomainGetsHTTPS() {
        #expect(OmniboxInput.parse("example.com") == .url(URL(string: "https://example.com")!))
        #expect(OmniboxInput.parse("a.b.c/path?q=1")
                == .url(URL(string: "https://a.b.c/path?q=1")!))
    }

    @Test func explicitSchemeIsPreserved() {
        #expect(OmniboxInput.parse("http://example.com") == .url(URL(string: "http://example.com")!))
        #expect(OmniboxInput.parse("about:blank") == .url(URL(string: "about:blank")!))
        #expect(OmniboxInput.parse("file:///tmp/x.html") == .url(URL(string: "file:///tmp/x.html")!))
    }

    /// localhost 一定要 http：開發伺服器幾乎都沒有 TLS，強制 https 等於連不上。
    @Test func localhostForcesHTTP() {
        #expect(OmniboxInput.parse("localhost:8080") == .url(URL(string: "http://localhost:8080")!))
        #expect(OmniboxInput.parse("localhost") == .url(URL(string: "http://localhost")!))
    }

    /// 主機名 + port 不是 scheme。這一條是實測撞到的：
    /// 舊版用 `^[a-z]+:` 判斷 scheme，`localhost:8080` 變成了 scheme 叫
    /// localhost 的怪 URL。
    @Test func hostWithPortIsNotAScheme() {
        #expect(OmniboxInput.parse("example.com:8080")
                == .url(URL(string: "https://example.com:8080")!))
        #expect(OmniboxInput.parse("127.0.0.1:3000")
                == .url(URL(string: "https://127.0.0.1:3000")!))
    }

    /// 一個字沒有點 → 搜尋，不是 `https://hello`。
    @Test func singleWordBecomesSearch() {
        #expect(OmniboxInput.parse("hello") == .search("hello"))
        #expect(OmniboxInput.parse("scope 瀏覽器") == .search("scope 瀏覽器"))
    }

    @Test func whitespaceIsTrimmed() {
        #expect(OmniboxInput.parse("  example.com \n") == .url(URL(string: "https://example.com")!))
        #expect(OmniboxInput.parse("   ") == nil)
        #expect(OmniboxInput.parse("") == nil)
    }

    @Test func searchExpandsToEngineURL() {
        let url = OmniboxInput.url(for: "hello world")
        #expect(url?.host() == "duckduckgo.com")
        #expect(url?.query()?.contains("hello%20world") == true)
    }

    @Test func urlPassesThroughUnchanged() {
        #expect(OmniboxInput.url(for: "example.com")?.absoluteString == "https://example.com")
    }
}
