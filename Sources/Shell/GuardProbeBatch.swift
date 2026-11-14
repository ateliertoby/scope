import Browser
import CEFContent
import Content
import Foundation

/// 一次掃描要問頁面的東西。
///
/// 純資料：哪一個分頁、它的 surface。`GuardProbeBatch` 只讀不改。
@MainActor
struct GuardProbeTarget {
    let id: UUID
    let surface: any ContentSurface
}

/// 一輪守衛探測。**全部在主執行緒，沒有 task group。**
///
/// 為甚麼不用 `withTaskGroup`：每個分頁要問兩句 JS，而 `evaluateJavaScript`
/// 本身已經是回呼式、而且保證會回（它有逾時）。用 task group 的代價是要
/// 處理 `any ContentSurface` 的 Sendable 問題，而換來的並行度在同一個
/// 執行緒上根本不存在 —— JS 的答案本來就會經 main runloop 回來。
///
/// 真正的風險不是速度，是**卡住**：若某一句 JS 的回呼永不出現，掃描就會
/// 永遠停在 `isScanning`，而症狀是「休眠整個停了，但沒有任何錯誤」。所以
/// 這裡有一條自己的整體逾時（`deadline`），到時用「已經拿到的答案 ＋ 其餘
/// 當未知」交差，並記一次 `overruns`。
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

    /// 自己保住自己。
    ///
    /// `probeGuards` 把 `start()` 交出去之後就沒有人持有這個物件了，而每一個
    /// JS 回呼用的是 `[weak self]`（改成強引用會形成
    /// surface → 回呼 → batch → surface 的環，要等逾時才斷）。
    /// `deliver()` 一定會被呼叫 —— 正常集齊，或者整體逾時 —— 那時放手。
    private var keepAlive: GuardProbeBatch?

    /// 整體逾時而提早交差的次數。單調遞增，診斷讀它。
    private(set) static var overruns = 0

    init(targets: [GuardProbeTarget],
         timeout: TimeInterval = 0.4,
         completion: @escaping ([UUID: EngineGuardAnswers]) -> Void) {
        self.targets = targets
        self.timeout = timeout
        self.completion = completion
    }

    /// 送出全部查詢。**一定會呼叫 `completion` 一次**（正常一輪或者整體逾時）。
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
                // 沒有引擎就沒有答案 —— 但四個都要記成「未知」，不是「安全」。
                engine[target.id] = .unavailable
                media[target.id] = .unknown
                form[target.id] = .unknown
                pending -= 2
                continue
            }

            // 兩個由引擎直接答（同步、便宜）。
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

        // 整體逾時。比單句逾時寬鬆：兩句可以是接力（先 media 回來、再 form），
        // 而單句自己的逾時已經在 `evaluateJavaScript` 裡。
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
