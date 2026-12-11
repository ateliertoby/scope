import AppKit
import Browser

/// 「服務」選單的入口。動作重用 `OpenURLPolicy`，與 `open -a`、拖放一致。
@MainActor
enum ServicesBridge {

    /// **必須與 `Info.plist` 的 `NSMessage`（`openURLFromService`）一致**，否則服務按下去沒有反應也沒有錯誤。
    static let messageSelector = NSSelectorFromString("openURLFromService:userData:error:")

    private(set) static var invocationCount = 0
    private(set) static var lastError: String?
    private(set) static var lastURLs: [URL] = []

    static func resetCountersForDiagnostics() {
        invocationCount = 0
        lastError = nil
        lastURLs = []
    }

    /// `nil` = 成功；非 `nil` = 系統會用 alert 顯示的錯誤訊息。
    static func handle(_ pasteboard: NSPasteboard) -> String? {
        invocationCount += 1

        let input = ServiceInput(pasteboard: pasteboard)
        let urls = ServiceURLs.extract(from: input.lines)
        NSLog("[scope] 服務：收到 %d 條字串 → %d 條網址（%@）",
              input.lines.count, urls.count, input.summary)

        guard !urls.isEmpty else {
            let message = "選取的內容不是可以開啟的網址（收到 \(input.summary)）"
            lastError = message
            return message
        }

        guard let controller = WindowManager.shared.frontController else {
            let message = "Scope 沒有可用的視窗"
            lastError = message
            return message
        }

        lastURLs = urls
        lastError = nil

        // 視窗可能被關掉過；`ensureVisible` 補的空白分頁會被 `open(urls:)` 換掉。
        controller.ensureVisible()
        NSApp.activate(ignoringOtherApps: true)
        controller.open(urls: urls)
        return nil
    }
}
