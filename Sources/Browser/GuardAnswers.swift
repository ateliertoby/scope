import Content
import Foundation

/// 要由引擎回答的四個守衛。`.unknown` 代表答不出來（JS 逾時、頁面未就緒），不可以寫成 `.safe`。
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

    /// 沒有引擎（休眠中、未建立）或者探測失敗。
    public static let unavailable = EngineGuardAnswers(playingMedia: .unknown,
                                                       unsubmittedForm: .unknown,
                                                       postResultPage: .unknown,
                                                       jsDialog: .unknown)

    /// 合成四個答案；各自的 `.unknown` 要保留，不可以互相掩蓋。
    public static func from(media: GuardVerdict,
                            form: GuardVerdict,
                            postResult: GuardVerdict,
                            jsDialog: GuardVerdict) -> EngineGuardAnswers {
        EngineGuardAnswers(playingMedia: media,
                           unsubmittedForm: form,
                           postResultPage: postResult,
                           jsDialog: jsDialog)
    }

    public var summary: String {
        "media=\(playingMedia.rawValue) form=\(unsubmittedForm.rawValue) "
            + "post=\(postResultPage.rawValue) dialog=\(jsDialog.rawValue)"
    }
}

/// 合成七個守衛的答案：`loading`／`activeDownload`／`findBar` 由殼層自己答，其餘四個由引擎答。
public enum GuardAnswers {

    /// `unanswered` 只在 `engine == nil` 時生效，供診斷覆寫；產品路徑用預設的 `.unknown`（不休眠）。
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
            // 逐個列出：新接上的守衛要明確表態，不可以默默放行。
            state.set(.playingMedia, unanswered)
            state.set(.unsubmittedForm, unanswered)
            state.set(.postResultPage, unanswered)
            state.set(.jsDialog, unanswered)
        }
        return state
    }
}
