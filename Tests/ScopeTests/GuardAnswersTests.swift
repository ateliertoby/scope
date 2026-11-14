import Content
import Foundation
import Testing

@testable import Browser

/// 三個「現在真的有答案」的守衛，與四個「C5 才會接」的守衛。
///
/// 這一組測試的目的不是「函式回傳甚麼」，而是**把「未知」釘死在型別層面**：
/// 只要有人把某一個未實作的守衛順手改成 `.safe`，這裡就會紅。
/// 那一個改動在產品上的意思就是「冇睇過就扔走使用者的分頁」。
struct GuardAnswersTests {

    private static let jsGuards: [HibernationGuard] = [
        .playingMedia, .unsubmittedForm, .postResultPage, .jsDialog
    ]

    @Test func 全部安靜時三個已知守衛都是安全() {
        let state = GuardAnswers.local(isLoading: false,
                                       hasActiveDownload: false,
                                       findBarOpenWithQuery: false)
        #expect(state.verdict(for: .loading) == .safe)
        #expect(state.verdict(for: .activeDownload) == .safe)
        #expect(state.verdict(for: .findBar) == .safe)
    }

    @Test func 載入中是不安全() {
        let state = GuardAnswers.local(isLoading: true,
                                       hasActiveDownload: false,
                                       findBarOpenWithQuery: false)
        #expect(state.verdict(for: .loading) == .unsafe)
    }

    @Test func 下載中是不安全() {
        let state = GuardAnswers.local(isLoading: false,
                                       hasActiveDownload: true,
                                       findBarOpenWithQuery: false)
        #expect(state.verdict(for: .activeDownload) == .unsafe)
    }

    @Test func findbar有查詢字是不安全() {
        let state = GuardAnswers.local(isLoading: false,
                                       hasActiveDownload: false,
                                       findBarOpenWithQuery: true)
        #expect(state.verdict(for: .findBar) == .unsafe)
    }

    /// 四個 C5 的守衛：**預設永遠是未知**，而未知在決策上等於「不休眠」。
    @Test func 四個未實作的守衛預設是未知() {
        let state = GuardAnswers.local(isLoading: false,
                                       hasActiveDownload: false,
                                       findBarOpenWithQuery: false)
        for guardName in Self.jsGuards {
            #expect(state.verdict(for: guardName) == .unknown,
                    "\(guardName.rawValue) 未接線之前必須是 unknown")
        }
        // 而且它們會令「全部安全」不成立 —— 也就是 C5 之前不會休眠任何分頁。
        #expect(!state.isAllSafe)
        #expect(state.firstBlocker?.0 == .playingMedia)
    }

    /// 診斷用的一格：把它們當安全之後，整組才會全部安全。
    /// 這一條同時證明「C3 的診斷之所以走得完，是因為它明確改了這一個參數」。
    @Test func 診斷可以把未實作的守衛當安全() {
        let state = GuardAnswers.local(isLoading: false,
                                       hasActiveDownload: false,
                                       findBarOpenWithQuery: false,
                                       unanswered: .safe)
        #expect(state.isAllSafe)
        for guardName in Self.jsGuards {
            #expect(state.verdict(for: guardName) == .safe)
        }
    }

    /// 未知與不安全在決策上等價（都不休眠），但理由要分得開。
    ///
    /// 注意 `firstBlocker` 依宣告次序回報：`playingMedia` 排在
    /// `activeDownload` 之前，所以「下載中」那一格要先把四個 C5 守衛
    /// 當安全，否則第一個攔下來的是「未知的 playingMedia」—— 那沒有錯，
    /// 只是不是這一條要驗的東西。
    @Test func 未知與不安全都會令決策不休眠而且理由不同() {
        let idle = HibernationPolicy.defaultThreshold + 1

        let unknown = GuardAnswers.local(isLoading: false, hasActiveDownload: false,
                                         findBarOpenWithQuery: false)
        #expect(HibernationPolicy.decide(isActive: false, idleFor: idle, guards: unknown)
                == .keep(.guardBlocked(.playingMedia, .unknown)))

        let unsafe = GuardAnswers.local(isLoading: false, hasActiveDownload: true,
                                        findBarOpenWithQuery: false,
                                        unanswered: .safe)
        #expect(HibernationPolicy.decide(isActive: false, idleFor: idle, guards: unsafe)
                == .keep(.guardBlocked(.activeDownload, .unsafe)))
    }

    // MARK: - 引擎答的四個（C5）

    /// 引擎答了就以引擎為準，`unanswered` 只在引擎答不出來時生效。
    @Test func 引擎有答案時不看unanswered() {
        let engine = EngineGuardAnswers(playingMedia: .safe, unsubmittedForm: .safe,
                                        postResultPage: .safe, jsDialog: .safe)
        // `unanswered: .unsafe` 是故意唱反調：若它仍然生效，四條會變成 unsafe。
        let state = GuardAnswers.local(isLoading: false, hasActiveDownload: false,
                                       findBarOpenWithQuery: false,
                                       engine: engine,
                                       unanswered: .unsafe)
        #expect(state.isAllSafe)
    }

    /// 沒有引擎（休眠中、未建立）→ 四個都未知，而不是安全。
    @Test func 沒有引擎時四個都是未知() {
        let state = GuardAnswers.local(isLoading: false, hasActiveDownload: false,
                                       findBarOpenWithQuery: false)
        for guardName in Self.jsGuards {
            #expect(state.verdict(for: guardName) == .unknown)
        }
        #expect(!state.isAllSafe)
    }

    /// 四條逐一都可以單獨攔下來 —— 每一條都要有「它自己」的證據，
    /// 否則其中一條永遠回安全也驗不出來（另外三條會先攔）。
    @Test func 四個引擎守衛逐個都可以攔住() {
        let idle = HibernationPolicy.defaultThreshold + 1
        let base = EngineGuardAnswers(playingMedia: .safe, unsubmittedForm: .safe,
                                      postResultPage: .safe, jsDialog: .safe)

        let cases: [(HibernationGuard, EngineGuardAnswers)] = [
            (.playingMedia, EngineGuardAnswers(playingMedia: .unsafe, unsubmittedForm: .safe,
                                               postResultPage: .safe, jsDialog: .safe)),
            (.unsubmittedForm, EngineGuardAnswers(playingMedia: .safe, unsubmittedForm: .unsafe,
                                                  postResultPage: .safe, jsDialog: .safe)),
            (.postResultPage, EngineGuardAnswers(playingMedia: .safe, unsubmittedForm: .safe,
                                                 postResultPage: .unsafe, jsDialog: .safe)),
            (.jsDialog, EngineGuardAnswers(playingMedia: .safe, unsubmittedForm: .safe,
                                           postResultPage: .safe, jsDialog: .unsafe)),
        ]

        for (expected, engine) in cases {
            let state = GuardAnswers.local(isLoading: false, hasActiveDownload: false,
                                           findBarOpenWithQuery: false, engine: engine)
            #expect(HibernationPolicy.decide(isActive: false, idleFor: idle, guards: state)
                    == .keep(.guardBlocked(expected, .unsafe)),
                    "應該由 \(expected.rawValue) 攔下來")
        }

        // 對照：全部安全時真的會休眠。沒有這一條，上面四條可以全部靠
        // 「永遠不休眠」而通過。
        let ok = GuardAnswers.local(isLoading: false, hasActiveDownload: false,
                                    findBarOpenWithQuery: false, engine: base)
        #expect(HibernationPolicy.decide(isActive: false, idleFor: idle, guards: ok) == .hibernate)
    }

    /// 引擎答「未知」與答「不安全」都要攔，但理由要分得開。
    @Test func 引擎的未知與不安全理由不同() {
        let idle = HibernationPolicy.defaultThreshold + 1
        let unknownAll = EngineGuardAnswers(playingMedia: .unknown, unsubmittedForm: .unknown,
                                            postResultPage: .unknown, jsDialog: .unknown)
        let state = GuardAnswers.local(isLoading: false, hasActiveDownload: false,
                                       findBarOpenWithQuery: false, engine: unknownAll)
        #expect(HibernationPolicy.decide(isActive: false, idleFor: idle, guards: state)
                == .keep(.guardBlocked(.playingMedia, .unknown)))

        // `summary` 要是「未知：…」而不是「擋住：…」—— 面板與 log 都讀它。
        #expect(KeepReason.guardBlocked(.playingMedia, .unknown).summary == "未知：playingMedia")
        #expect(KeepReason.guardBlocked(.playingMedia, .unsafe).summary == "擋住：playingMedia")
    }

    /// 四個引擎守衛的字串摘要（診斷 log 讀它）。
    @Test func 引擎答案的摘要有四條() {
        let engine = EngineGuardAnswers(playingMedia: .safe, unsubmittedForm: .unsafe,
                                        postResultPage: .unknown, jsDialog: .safe)
        #expect(engine.summary == "media=safe form=unsafe post=unknown dialog=safe")
        #expect(EngineGuardAnswers.unavailable.summary
                == "media=unknown form=unknown post=unknown dialog=unknown")
    }

}
