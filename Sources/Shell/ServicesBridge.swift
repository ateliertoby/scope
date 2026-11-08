import AppKit
import Browser

/// 「服務」選單的入口：別的 app 把選取的文字／網址交給我們。
///
/// 這一層存在的理由與 C5 的 `OpenURLRouter` 一樣：**入口要可數**。
/// 服務是由 `pbs`（pasteboard server）派進來的，它不經 Apple Event、
/// 不經 `application(_:open:)`，所以「分頁有沒有開」無法分辨是「服務真的
/// 被呼叫了」還是「某條別的路徑剛好也開了分頁」。計數器把這兩件事分開。
///
/// 動作本身重用自己的政策（`OpenURLPolicy`），不另寫一套：
/// 服務、`open -a`、拖放三條路最後都應該做出同一個決定。
@MainActor
enum ServicesBridge {

    /// 服務訊息的 selector。名稱來自 `Info.plist` 的 `NSServices` → `NSMessage`。
    ///
    /// **兩處必須一致**：plist 寫 `openURLFromService`，這裡就必須是
    /// `openURLFromService:userData:error:`。不一致的症狀是服務出現在選單裡、
    /// 按下去毫無反應且沒有錯誤 —— 因為 `pbs` 在 responder chain 上找不到它。
    static let messageSelector = NSSelectorFromString("openURLFromService:userData:error:")

    private(set) static var invocationCount = 0
    private(set) static var lastError: String?
    private(set) static var lastURLs: [URL] = []

    static func resetCountersForDiagnostics() {
        invocationCount = 0
        lastError = nil
        lastURLs = []
    }

    /// 處理一次服務請求。回傳 `nil` = 成功；非 `nil` = 要給系統顯示的錯誤訊息
    /// （系統會把它放進一個 alert）。
    static func handle(_ pasteboard: NSPasteboard) -> String? {
        invocationCount += 1

        let input = ServiceInput(pasteboard: pasteboard)
        let urls = ServiceURLs.extract(from: input.lines)
        NSLog("[scope] 服務：收到 %d 條字串 → %d 條網址（%@）",
              input.lines.count, urls.count, input.summary)

        guard !urls.isEmpty else {
            // 一定要回錯誤：靜靜不做，使用者只會覺得「這功能壞了」，
            // 而我們連一個可以查的字串都沒有。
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

        // 視窗可能被關掉過（C6：最後一個分頁被拖出去）。`ensureVisible` 在
        // 沒有分頁時補一個空白分頁，接著 `open(urls:)` 會把那個空白分頁換掉
        // —— 與冷啟動帶網址的行為一致。
        controller.ensureVisible()
        NSApp.activate(ignoringOtherApps: true)
        controller.open(urls: urls)
        return nil
    }
}
