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

    /// surface 要求**開一個新分頁**。
    ///
    /// 三個來源，對殼層來說是同一個動作：
    /// - 頁面裡的 `target="_blank"` 連結
    /// - 頁面 JS 呼叫 `window.open()`
    /// - 右鍵「在新分頁開啟連結／圖片」
    ///
    /// 為什麼由 delegate 決定而不是 surface 自己做：surface 不知道自己在第幾個
    /// tab，也不應該知道。它只回報「有人要在新分頁開這個網址，要前景還是背景」，
    /// 「新分頁插在哪、要不要切過去」是 store 的事。
    ///
    /// `foreground == false` 代表背景開（例如 ⌘ 點連結）；請求本身沒有指定時
    /// 一律前景，與 Safari 一致。
    func surface(_ surface: any ContentSurface, requestOpenNewTab url: URL, foreground: Bool)

    /// 頁內搜尋有結果了（`CefFindHandler::OnFindResult`）。
    ///
    /// 回報的是「引擎找到幾個」，**不是**「find bar 該顯示甚麼」——
    /// 後者是 `FindState.summary` 的事，而且要有 `nil`（未到）與 `0`（沒有）
    /// 的分別。引擎那一層沒有資格決定 UI 上寫 `0/0` 還是 `…`。
    func surface(_ surface: any ContentSurface, didFind result: FindResult)
}

public extension ContentSurfaceDelegate {
    /// 預設是空的：不是每個 surface（M0 的 stub、日後的 hibernated tab）
    /// 都支援頁內搜尋，強迫它們寫一個空方法只是噪音。
    func surface(_ surface: any ContentSurface, didFind result: FindResult) {}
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

    /// 頁內搜尋（⌘F）。`findNext == false` 代表**開一個新搜尋**（換了字或者
    /// 重新打開 find bar）；`true` 代表在同一個搜尋裡前後跳。
    ///
    /// 這個區分是 CEF API 的一部分（`CefBrowserHost::Find` 的 `findNext`），
    /// 而且不是最佳化：`findNext: false` 會重設搜尋狀態並由頁面開頭掃起，
    /// 若前後跳也用 `false`，按「下一個」永遠停在第一個。
    func find(_ text: String, forward: Bool, findNext: Bool)

    /// 停止搜尋並**清掉高亮**（ESC）。留下黃色 highlight 比不關 find bar 更糟：
    /// 使用者會以為選取還在，按 ⌘C 卻拿到別的東西。
    func stopFinding()
}

public extension ContentSurface {
    func close() {}
    func focusContent() {}
    func find(_ text: String, forward: Bool, findNext: Bool) {}
    func stopFinding() {}
}
