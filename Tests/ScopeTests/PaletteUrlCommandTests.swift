import Foundation
import Testing

@testable import Browser

/// `PaletteUrlCommand` 的測試。
///
/// 這裡每一條都對應一個「看起來很合理、但實際會壞」的寫法。最重要的是
/// `commandWordIsNotAURL` —— 它鎖住的是「用 `parse` 而不是 `url(for:)`」
/// 這個決定：後者會把 `reload` 變成 DuckDuckGo 搜尋網址，於是命令面板
/// 永遠有一條「前往 …」壓在最前面，命令全部選不到。
@Suite("命令面板的網址候選")
struct PaletteUrlCommandTests {

    @Test("只有主機名 → 補 https")
    func plainHost() {
        let target = PaletteUrlCommand.target(for: "example.com")
        #expect(target?.url.absoluteString == "https://example.com")
        #expect(target?.subtitle == "https://example.com")
        #expect(target?.title == "前往 example.com")
    }

    @Test("已有 scheme 就原樣保留")
    func schemedURLIsKept() {
        #expect(PaletteUrlCommand.target(for: "https://a.test/x?q=1")?.url.absoluteString
                == "https://a.test/x?q=1")
        #expect(PaletteUrlCommand.target(for: "file:///tmp/a.html")?.url.isFileURL == true)
    }

    @Test("localhost 走 http，不是 https")
    func localhostGoesHTTP() {
        #expect(PaletteUrlCommand.target(for: "localhost:8080")?.url.absoluteString
                == "http://localhost:8080")
        #expect(PaletteUrlCommand.target(for: "localhost")?.url.absoluteString
                == "http://localhost")
    }

    @Test("主機名帶 port 也是網址")
    func hostWithPort() {
        #expect(PaletteUrlCommand.target(for: "example.com:8080")?.url.absoluteString
                == "https://example.com:8080")
        #expect(PaletteUrlCommand.target(for: "127.0.0.1:3000")?.url.absoluteString
                == "https://127.0.0.1:3000")
    }

    /// 這一條是整個檔案的重點。
    @Test("命令字不是網址")
    func commandWordIsNotAURL() {
        // 若改用 `OmniboxInput.url(for:)`，以下每一個都會變成 DuckDuckGo 網址。
        #expect(PaletteUrlCommand.target(for: "reload") == nil)
        #expect(PaletteUrlCommand.target(for: "new") == nil)
        #expect(PaletteUrlCommand.target(for: "tab") == nil)
        #expect(PaletteUrlCommand.target(for: "新分頁") == nil)
        #expect(PaletteUrlCommand.target(for: "關閉分頁") == nil)
    }

    @Test("有空白的是搜尋字，不是網址")
    func wordsWithSpaces() {
        #expect(PaletteUrlCommand.target(for: "hello world") == nil)
        #expect(PaletteUrlCommand.target(for: "example.com foo") == nil)
    }

    @Test("空查詢沒有候選")
    func emptyQuery() {
        #expect(PaletteUrlCommand.target(for: "") == nil)
        #expect(PaletteUrlCommand.target(for: "   ") == nil)
        #expect(PaletteUrlCommand.target(for: "\n\t") == nil)
    }

    @Test("前後空白會被修剪")
    func whitespaceIsTrimmed() {
        #expect(PaletteUrlCommand.target(for: "  example.com  ")?.url.absoluteString
                == "https://example.com")
        #expect(PaletteUrlCommand.target(for: "  example.com  ")?.title == "前往 example.com")
    }

    @Test("過長的輸入不做候選")
    func veryLongInput() {
        let long = String(repeating: "a", count: 3000) + ".com"
        #expect(PaletteUrlCommand.target(for: long) == nil)
    }
}
