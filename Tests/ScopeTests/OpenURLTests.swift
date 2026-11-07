import Foundation
import Testing

import Browser

/// C5：系統送來的網址要怎麼變成動作。
///
/// 這一層是純值運算，所以每一種「分頁狀態 × 網址」的組合都可以在這裡跑完；
/// 真 app 那一層（Apple Event 有沒有送到）由 `SCOPE_OPENURL_WARM_TEST`
/// 與 `scripts/browser-test.sh` 的冷啟動測試覆蓋。
@Suite("系統開啟網址的決策")
struct OpenURLPolicyTests {

    private func url(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            fatalError("測試網址寫錯了：\(string)")
        }
        return url
    }

    private var blank: OpenURLTabState {
        OpenURLTabState(url: url("about:blank"), isActive: true)
    }

    @Test("只收 http／https／file")
    func schemeWhitelist() {
        #expect(OpenURLPolicy.accepts(url("https://example.com/a")))
        #expect(OpenURLPolicy.accepts(url("http://example.com")))
        #expect(OpenURLPolicy.accepts(URL(fileURLWithPath: "/tmp/a.html")))
    }

    @Test("javascript:／data:／about:／mailto: 一律不接")
    func unsafeSchemesRejected() {
        #expect(!OpenURLPolicy.accepts(url("javascript:alert(1)")))
        #expect(!OpenURLPolicy.accepts(url("data:text/html,<b>x</b>")))
        #expect(!OpenURLPolicy.accepts(url("about:blank")))
        #expect(!OpenURLPolicy.accepts(url("mailto:a@example.com")))
    }

    @Test("file:// 沒有路徑不是可開啟的檔案")
    func emptyFileRejected() {
        #expect(!OpenURLPolicy.accepts(url("file:///")))
    }

    @Test("唯一一個未動過的空白分頁 → 換掉它，不是再開一個")
    func reuseSingleBlank() {
        let decisions = OpenURLPolicy.decide(urls: [url("https://one.example/")], tabs: [blank])
        #expect(decisions == [.reuseOnlyTab(url("https://one.example/"))])
    }

    @Test("已經有兩個分頁 → 開新分頁（覆蓋掉的話使用者會失去正在看的那一頁）")
    func noReuseWhenMultipleTabs() {
        let tabs = [OpenURLTabState(url: url("https://a.example/")),
                    OpenURLTabState(url: url("about:blank"), isActive: true)]
        let decisions = OpenURLPolicy.decide(urls: [url("https://b.example/")], tabs: tabs)
        #expect(decisions == [.newTab(url("https://b.example/"), foreground: true)])
    }

    @Test("唯一的分頁已經有內容 → 開新分頁，不可以蓋掉")
    func noReuseWhenNotBlank() {
        let tabs = [OpenURLTabState(url: url("https://reading.example/article"))]
        let decisions = OpenURLPolicy.decide(urls: [url("https://other.example/")], tabs: tabs)
        #expect(decisions == [.newTab(url("https://other.example/"), foreground: true)])
    }

    @Test("一個空白分頁 + 兩個網址：第一個換掉空白，第二個背景開新分頁")
    func reuseThenBackground() {
        let first = url("https://one.example/")
        let second = url("https://two.example/")
        let decisions = OpenURLPolicy.decide(urls: [first, second], tabs: [blank])
        #expect(decisions == [.reuseOnlyTab(first), .newTab(second, foreground: false)])
    }

    @Test("一次多個網址：只有第一個取得焦點")
    func onlyFirstForeground() {
        let tabs = [OpenURLTabState(url: url("https://a.example/"), isActive: true)]
        let urls = [url("https://b.example/"), url("https://c.example/"), url("https://d.example/")]
        #expect(OpenURLPolicy.decide(urls: urls, tabs: tabs) == [
            .newTab(urls[0], foreground: true),
            .newTab(urls[1], foreground: false),
            .newTab(urls[2], foreground: false),
        ])
    }

    @Test("重複的網址只處理一次（Finder 對同一個檔案有時會送兩次）")
    func duplicatesCollapsed() {
        let same = url("https://same.example/")
        let tabs = [OpenURLTabState(url: url("https://a.example/"))]
        #expect(OpenURLPolicy.decide(urls: [same, same], tabs: tabs)
                == [.newTab(same, foreground: true)])
    }

    @Test("不認識的 scheme 不會消耗掉空白分頁")
    func ignoredDoesNotConsumeBlank() {
        let decisions = OpenURLPolicy.decide(
            urls: [url("javascript:alert(1)"), url("https://ok.example/")],
            tabs: [blank]
        )
        #expect(decisions == [
            .ignore(url("javascript:alert(1)")),
            .reuseOnlyTab(url("https://ok.example/")),
        ])
    }

    @Test("全部都不認識 → 全部忽略，不開任何分頁")
    func allIgnored() {
        let decisions = OpenURLPolicy.decide(urls: [url("mailto:a@example.com")], tabs: [blank])
        #expect(decisions == [.ignore(url("mailto:a@example.com"))])
    }

    @Test("空輸入 → 沒有動作")
    func emptyInput() {
        #expect(OpenURLPolicy.decide(urls: [], tabs: [blank]).isEmpty)
    }
}

// MARK: - 分頁換網址

@Suite("分頁換網址（外部開啟時的空白分頁）")
@MainActor
struct TabStoreSetURLTests {

    private func makeStore() -> TabStore {
        TabStore { FakeSurface(frame: .zero) }
    }

    @Test("換掉網址會通知，而且標題由新網址重新給")
    func setURLNotifies() {
        let store = makeStore()
        store.newTab(url: URL(string: "about:blank")!)
        var notifications = 0
        store.onChange = { notifications += 1 }

        let target = URL(string: "https://one.example/page")!
        store.setURL(target, for: store.tabs[0].id)

        #expect(store.tabs[0].url == target)
        #expect(store.tabs[0].title == "one.example")
        // 沒有通知的話分頁上仍然寫 about:blank —— 重新整理一次就會好，
        // 看起來像隨機的顯示問題。
        #expect(notifications == 1)
    }

    @Test("未知的 id 不會改到任何分頁")
    func unknownIDIgnored() {
        let store = makeStore()
        store.newTab(url: URL(string: "about:blank")!)
        store.setURL(URL(string: "https://one.example/")!, for: UUID())
        #expect(store.tabs[0].url.absoluteString == "about:blank")
    }
}
