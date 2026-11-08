import Foundation

/// 分享面板裡要放的一件東西。
///
/// 刻意不用 `Any`：`[Any]` 沒有辦法比對，於是「分享一個沒有標題的頁面」
/// 只能靠「有沒有 crash」來驗 —— 那種斷言在功能完全壞掉時也照樣綠。
/// 這一層只吐得出兩種東西，所以每一種組合都可以在單元測試裡逐個 assert。
public enum ShareItem: Equatable, Sendable {
    case url(URL)
    case text(String)
}

/// 決定「分享這一頁時要放什麼」。
///
/// 為甚麼要抽出來：`NSSharingServicePicker` 的可用服務是**由 items 推導**的
/// （只給 URL，出現的是 Mail／訊息／AirDrop；多一個字串，某些服務就會消失）。
/// 所以 items 的形狀不是風格問題，是功能問題，必須有測試鎖住。
public enum SharePayload {

    /// 這一頁可以分享嗎。
    ///
    /// 判斷與「系統送進來的網址」共用同一條白名單（`OpenURLPolicy`）：
    /// `about:blank` 沒有網址可以給人、`javascript:` 不是一個頁面。
    /// 兩處各寫一份的話，總有一天會出現「可以開但不可以分享」的頁面，
    /// 而使用者只會見到按了沒反應。
    public static func canShare(url: URL?) -> Bool {
        guard let url else { return false }
        return OpenURLPolicy.accepts(url)
    }

    /// 分享面板的 items。
    ///
    /// 三條規則：
    /// 1. **網址一定在**。這是「分享這一頁」的最小意義，也是唯一所有服務都收的型別。
    /// 2. **標題只有非空、而且與網址不同時才加**。空字串會變成 picker 裡一格
    ///    空白（有些服務甚至會當成一件「東西」而令整個 picker 沒有可用項目）。
    /// 3. **不加其他東西**（不要縮圖、不要正文）。抓正文要再打一次網路，
    ///    而分享是一個「我按了就要有反應」的動作。
    public static func items(url: URL, title: String) -> [ShareItem] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != url.absoluteString else {
            return [.url(url)]
        }
        return [.url(url), .text(trimmed)]
    }
}
