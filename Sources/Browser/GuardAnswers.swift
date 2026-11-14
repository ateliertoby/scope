import Content
import Foundation

/// 引擎（CEF）才答得出的四個守衛的答案。
///
/// **為甚麼不是一個 `GuardState`**：`GuardState` 是「七個答案的集合」，
/// 而這一組只是其中四個。分開之後，殼層把「我知道的」交給
/// `GuardAnswers.local` 合成時，其餘三個（載入中、下載、find bar）仍然由
/// 殼層自己填 —— 誰答哪幾條是一眼看得出來的。
///
/// 四個都是三態。`.unknown` 不是保守估計，是**事實**：JS 逾時、頁面未就緒、
/// 對話盒狀態拿不到。把它寫成 `.safe` 就是把「不知道」當成「可以」。
public struct EngineGuardAnswers: Sendable, Equatable {

    public var playingMedia: GuardVerdict
    public var unsubmittedForm: GuardVerdict
    public var postResultPage: GuardVerdict
    public var jsDialog: GuardVerdict

    public init(playingMedia: GuardVerdict,
                unsubmittedForm: GuardVerdict,
                postResultPage: GuardVerdict,
                jsDialog: GuardVerdict) {
        self.playingMedia = playingMedia
        self.unsubmittedForm = unsubmittedForm
        self.postResultPage = postResultPage
        self.jsDialog = jsDialog
    }

    /// 四個全部未知 —— 沒有引擎（休眠中、未建立）或者探測失敗。
    public static let unavailable = EngineGuardAnswers(playingMedia: .unknown,
                                                       unsubmittedForm: .unknown,
                                                       postResultPage: .unknown,
                                                       jsDialog: .unknown)

    /// 兩個要問頁面的、兩個要問引擎的，合成一個。
    ///
    /// 媒體與表單一起回 `.unknown` 的情況（頁面完全答不出話）要照樣保留
    /// 兩個「未知」，不可以互相掩蓋：log 上寫「未知：playingMedia」與
    /// 「未知：unsubmittedForm」指向不同的修法。
    public static func from(media: GuardVerdict,
                            form: GuardVerdict,
                            postResult: GuardVerdict,
                            jsDialog: GuardVerdict) -> EngineGuardAnswers {
        EngineGuardAnswers(playingMedia: media,
                           unsubmittedForm: form,
                           postResultPage: postResult,
                           jsDialog: jsDialog)
    }

    /// 診斷用：一行講清楚四條。
    public var summary: String {
        "media=\(playingMedia.rawValue) form=\(unsubmittedForm.rawValue) "
            + "post=\(postResultPage.rawValue) dialog=\(jsDialog.rawValue)"
    }
}

/// 把「殼層現在真的知道的事實」變成七個守衛的答案。
///
/// **為甚麼要一個純函數**：守衛有一半分不出答案（要 JS、要 CEF handler），
/// 而「分不出答案」與「明確安全」在程式碼裡很容易寫成同一個 `false`。
/// 這一段把「知道的部分」與「不知道的部分」分開，兩者都釘在單元測試裡。
///
/// 三個由殼層自己答：
/// - `loading`：`TabModel.isLoading`（引擎回報）
/// - `activeDownload`：`DownloadCenter` 逐 tab 查（下載本身已有 `tabID`）
/// - `findBar`：`FindState.isOpen && !query.isEmpty`（逐 tab）
///
/// 四個由引擎答（C5 接上）：`EngineGuardAnswers`。
///
/// **C5 之前**這四個永遠是 `.unknown`，而 `.unknown` 在 `HibernationPolicy`
/// 裡等於「不休眠」—— 也就是說 C3／C4 那兩輪，產品實際上永遠不會休眠。
/// 那時是對的（我們真的不知道），現在不是：四個都有真的答案了。
public enum GuardAnswers {

    /// 組出答案。
    ///
    /// `unanswered` 只在**引擎答不出來**的時候生效（`engine == nil`）。
    /// 它存在的理由是診斷：C3／C4 的腳本要在「四個守衛還沒有來源」的世界裡
    /// 走完休眠那條路。產品路徑永遠用預設值，而那一個呼叫點只有一個
    /// （見 `BrowserWindowController.hibernationCandidates`）。
    ///
    /// C5 之後 `engine` 幾乎一定有值，於是 `unanswered` 在產品路徑上
    /// 不再有作用 —— 這是刻意的收窄，不是遺漏。
    public static func local(isLoading: Bool,
                             hasActiveDownload: Bool,
                             findBarOpenWithQuery: Bool,
                             engine: EngineGuardAnswers? = nil,
                             unanswered: GuardVerdict = .unknown) -> GuardState {
        var state = GuardState()
        state.set(.loading, isLoading ? .unsafe : .safe)
        state.set(.activeDownload, hasActiveDownload ? .unsafe : .safe)
        state.set(.findBar, findBarOpenWithQuery ? .unsafe : .safe)
        if let engine {
            state.set(.playingMedia, engine.playingMedia)
            state.set(.unsubmittedForm, engine.unsubmittedForm)
            state.set(.postResultPage, engine.postResultPage)
            state.set(.jsDialog, engine.jsDialog)
        } else {
            // 四個引擎守衛。**不可以用 `for ... where true { set(.safe) }` 之類
            // 的寫法順手放行**：這裡逐個列出，是為了令每一個新接上的守衛
            // 都要改一行，而不是悄悄地跟大隊。
            state.set(.playingMedia, unanswered)
            state.set(.unsubmittedForm, unanswered)
            state.set(.postResultPage, unanswered)
            state.set(.jsDialog, unanswered)
        }
        return state
    }
}
