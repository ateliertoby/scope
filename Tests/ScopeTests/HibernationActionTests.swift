import AppKit
import Content
import Foundation
import Testing

@testable import Browser

/// `TabStore.hibernate` / `wake` 的語義。
///
/// 這一層的每一個拒絕都對應一個「在真機上看不出來」的錯：
/// 休眠前景分頁會被 hydrate 立刻拆掉、重複休眠會寫兩張圖、
/// 沒有清 find 狀態會令喚醒之後顯示一個不存在的 `3/17`。
@MainActor
struct HibernationActionTests {

    private static let url = URL(string: "https://example.com/page")!

    private func makeStore() -> TabStore {
        TabStore { FakeSurface(frame: .zero) }
    }

    private func state(reason: String = "測試") -> HibernatedState {
        HibernatedState(url: Self.url, title: "Page",
                        hibernatedAt: Date(timeIntervalSince1970: 1_000),
                        reason: reason)
    }

    @Test func 休眠會換掉surface並記下狀態() {
        let store = makeStore()
        let first = store.newTab(url: Self.url)
        let second = store.newTab(url: Self.url)
        #expect(store.activeID == second.id)

        let original = first.surface as? FakeSurface
        let card = HibernatedSurface(url: Self.url, title: "Page", state: state())
        #expect(store.hibernate(id: first.id, state: state(), surface: card))

        #expect(first.surface === card)
        #expect(first.hibernated == state())
        #expect(original?.closeCount == 1, "舊引擎一定要收尾，否則 renderer 留在背景")
        #expect(store.dormantCount == 1)
    }

    @Test func 休眠會發通知而換surface不會() {
        let store = makeStore()
        let first = store.newTab(url: Self.url)
        _ = store.newTab(url: Self.url)
        var notifications = 0
        store.onChange = { notifications += 1 }

        // `replaceSurface` 刻意不通知（hydrate 的中間狀態）。
        _ = store.replaceSurface(of: first.id, with: FakeSurface(frame: .zero))
        #expect(notifications == 0)

        // 休眠要通知：分頁列與面板要更新。
        #expect(store.hibernate(id: first.id, state: state(),
                                surface: HibernatedSurface(url: Self.url, title: "Page")))
        #expect(notifications == 1)
    }

    @Test func 拒絕休眠前景分頁() {
        let store = makeStore()
        let only = store.newTab(url: Self.url)
        #expect(store.activeID == only.id)

        #expect(!store.hibernate(id: only.id, state: state(),
                                 surface: HibernatedSurface(url: Self.url, title: "Page")),
                "前景分頁被休眠的話，下一次 notify 就會被 hydrate 拆掉")
        #expect(only.hibernated == nil)
        #expect(store.dormantCount == 0)
    }

    @Test func 拒絕重複休眠() {
        let store = makeStore()
        let first = store.newTab(url: Self.url)
        _ = store.newTab(url: Self.url)

        #expect(store.hibernate(id: first.id, state: state(reason: "第一次"),
                                surface: HibernatedSurface(url: Self.url, title: "Page")))
        let again = state(reason: "第二次")
        #expect(!store.hibernate(id: first.id, state: again,
                                 surface: SnapshotSurface(state: again) { nil }))
        #expect(first.hibernated?.reason == "第一次", "第二次不可以覆蓋第一次的狀態")
        #expect(store.dormantCount == 1)
    }

    @Test func 休眠一個不存在的分頁回false() {
        let store = makeStore()
        _ = store.newTab(url: Self.url)
        #expect(!store.hibernate(id: UUID(), state: state(),
                                 surface: HibernatedSurface(url: Self.url, title: "Page")))
    }

    @Test func 休眠會清掉find的計數但保留查詢字() {
        let store = makeStore()
        let first = store.newTab(url: Self.url)
        _ = store.newTab(url: Self.url)

        first.find.query = "scope"
        first.find.isOpen = true
        first.find.beginSearch("scope")
        first.find.apply(FindResult(identifier: 1, matchCount: 17, activeOrdinal: 3, isFinal: true))
        #expect(first.find.summary == "3/17")

        _ = store.hibernate(id: first.id, state: state(),
                            surface: HibernatedSurface(url: Self.url, title: "Page"))

        #expect(first.find.query == "scope", "下次 ⌘F 應該見到上次打過的字")
        #expect(first.find.matchCount == nil)
        #expect(!first.find.isOpen, "喚醒之後頁面沒有高亮，bar 不可以仍然顯示 3/17")
        #expect(first.find.summary == "")
    }

    @Test func 喚醒會換回真引擎並清掉狀態() {
        let store = makeStore()
        let first = store.newTab(url: Self.url)
        _ = store.newTab(url: Self.url)

        let card = HibernatedSurface(url: Self.url, title: "Page", state: state())
        #expect(store.hibernate(id: first.id, state: state(), surface: card))
        #expect(store.dormantCount == 1)

        var received: HibernatedState?
        let engine = FakeSurface(frame: .zero)
        #expect(store.wake(id: first.id) { previous in
            received = previous
            return engine
        })
        #expect(first.surface === engine)
        #expect(first.hibernated == nil)
        #expect(store.dormantCount == 0)
        #expect(received == state(), "C4 要靠這一份做 scrollTo")
    }

    @Test func 喚醒不存在的分頁回false() {
        let store = makeStore()
        #expect(!store.wake(id: UUID()) { _ in FakeSurface(frame: .zero) })
    }
}
