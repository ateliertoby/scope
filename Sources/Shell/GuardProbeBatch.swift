import Browser
import CEFContent
import Content
import Foundation

/// 一次掃描要問頁面的東西：哪一個分頁、它的 surface。
@MainActor
struct GuardProbeTarget {
    let id: UUID
    let surface: any ContentSurface
}

/// 一輪守衛探測，全部在主執行緒；JS 的答案本來就經 main runloop 回來，task group 沒有好處。
/// 整體逾時後，未回的答案一律當未知交差，否則一個不回的回呼會令掃描永遠停住。
@MainActor
final class GuardProbeBatch {

    private let targets: [GuardProbeTarget]
    private let timeout: TimeInterval
    private let completion: ([UUID: EngineGuardAnswers]) -> Void

    private var pending = 0
    private var media: [UUID: GuardVerdict] = [:]
    private var form: [UUID: GuardVerdict] = [:]
    private var engine: [UUID: EngineGuardAnswers] = [:]
    private var finished = false

    /// 自己保住自己：沒有其他人持有這個物件，而 JS 回呼用 `[weak self]` 避免循環引用。
    /// `deliver()` 一定會被呼叫，那時放手。
    private var keepAlive: GuardProbeBatch?

    /// 整體逾時而提早交差的次數，供診斷讀取。
    private(set) static var overruns = 0

    init(targets: [GuardProbeTarget],
         timeout: TimeInterval = 0.4,
         completion: @escaping ([UUID: EngineGuardAnswers]) -> Void) {
        self.targets = targets
        self.timeout = timeout
        self.completion = completion
    }

    /// 送出全部查詢，一定會呼叫 `completion` 一次。
    func start() {
        keepAlive = self
        guard !targets.isEmpty else {
            finished = true
            return completion([:])
        }
        pending = targets.count * 2

        for target in targets {
            guard let engineSurface = target.surface as? CEFSurface,
                  engineSurface.isBrowserCreated else {
                // 沒有引擎就沒有答案：四個都記成「未知」，不是「安全」。
                engine[target.id] = .unavailable
                media[target.id] = .unknown
                form[target.id] = .unknown
                pending -= 2
                continue
            }

            let postResult: GuardVerdict
            switch engineSurface.postDataNavigation {
            case .none: postResult = .unknown
            case .some(true): postResult = .unsafe
            case .some(false): postResult = .safe
            }
            engine[target.id] = EngineGuardAnswers(playingMedia: .unknown,
                                                   unsubmittedForm: .unknown,
                                                   postResultPage: postResult,
                                                   jsDialog: engineSurface.hasOpenJSDialog ? .unsafe : .safe)

            target.surface.evaluateJavaScript(GuardScripts.mediaExpression, timeout: timeout) { [weak self] raw in
                self?.noteMedia(GuardScripts.parseMedia(raw), for: target.id)
            }
            target.surface.evaluateJavaScript(GuardScripts.formExpression, timeout: timeout) { [weak self] raw in
                self?.noteForm(GuardScripts.parseForm(raw), for: target.id)
            }
        }

        if pending <= 0 {
            return deliver()
        }

        // 比單句逾時寬鬆：兩句可以是接力的。
        let deadline = timeout * 2 + 0.2
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in
            guard let self, !self.finished else { return }
            GuardProbeBatch.overruns += 1
            NSLog("[scope] 守衛探測：整體逾時 %.1fs，用已拿到的答案交差（%d 個未回）",
                  deadline, self.pending)
            self.deliver()
        }
    }

    private func noteMedia(_ verdict: GuardVerdict, for id: UUID) {
        guard !finished else { return }
        media[id] = verdict
        pending -= 1
        if pending <= 0 { deliver() }
    }

    private func noteForm(_ verdict: GuardVerdict, for id: UUID) {
        guard !finished else { return }
        form[id] = verdict
        pending -= 1
        if pending <= 0 { deliver() }
    }

    private func deliver() {
        guard !finished else { return }
        finished = true
        keepAlive = nil

        var result: [UUID: EngineGuardAnswers] = [:]
        for target in targets {
            let base = engine[target.id] ?? .unavailable
            result[target.id] = EngineGuardAnswers(playingMedia: media[target.id] ?? .unknown,
                                                   unsubmittedForm: form[target.id] ?? .unknown,
                                                   postResultPage: base.postResultPage,
                                                   jsDialog: base.jsDialog)
        }
        completion(result)
    }
}
