import AppKit

/// 內容層回報給殼層的事件。
///
/// M0 由 `StubSurface` 假裝發出；M1 之後由 `CEFSurface` 從 CEF 的
/// `CefLoadHandler` / `CefDisplayHandler` 轉發。殼層不需要知道差別。
@MainActor
public protocol ContentSurfaceDelegate: AnyObject {
    func surfaceDidStartLoading(_ surface: any ContentSurface)
    func surfaceDidFinishLoading(_ surface: any ContentSurface)
    func surfaceDidUpdateTitle(_ surface: any ContentSurface)
    func surfaceDidUpdateURL(_ surface: any ContentSurface)
    func surfaceDidFail(_ surface: any ContentSurface, error: any Error)
}

/// 引擎接縫。
///
/// 這是整個專案最重要的抽象：殼層（Shell）只透過這個協定跟「會渲染網頁的東西」溝通。
/// 驗收方式：M1 接上 Chromium 時，只應該新增一個實作（CEFSurface + 一條 .mm），
/// 而不改動 `Sources/Shell/` 任何一行。若到時要改 Shell，就是這個協定設計錯了。
@MainActor
public protocol ContentSurface: AnyObject {
    /// 要掛進 tab 容器的 view。windowed 模式下這會是 Chromium 的原生 view。
    var view: NSView { get }

    var delegate: (any ContentSurfaceDelegate)? { get set }

    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    var title: String? { get }
    var currentURL: URL? { get }

    func load(_ url: URL)
    func stopLoading()
    func reload()
    func goBack()
    func goForward()

    /// 分頁被關閉時呼叫，由 surface 自己決定要釋放什麼。
    ///
    /// M0 的 `StubSurface` 沒有東西要放，所以預設實作是空的。M1 的
    /// `CEFSurface` 必須在這裡關掉 CEF 的 browser —— 否則關 tab 只是把 view
    /// 從畫面上拿走，renderer 進程仍然活著，記憶體不會回來。
    ///
    /// 這個方法是**非同步**的語義：CEF 收到 `CloseBrowser` 之後才會回報
    /// `OnBeforeClose`。實作要負責在自己還活著之前保住生命週期。
    func close()

    /// 把鍵盤焦點交給內容。
    ///
    /// 殼層會在三個時機呼叫：分頁切到前景、視窗成為 key window、以及
    /// 內容層剛完成建立。實作要負責「未就緒就排隊」，因為這三個時機
    /// 都可能早於引擎真正建立完成。
    ///
    /// M0 的 `StubSurface` 沒有東西可聚焦，所以預設實作是空的。
    func focusContent()
}

public extension ContentSurface {
    func close() {}
    func focusContent() {}
}
