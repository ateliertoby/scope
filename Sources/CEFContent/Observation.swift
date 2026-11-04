import CEFKit

/// M2 觀測層對殼層的介面。
///
/// 為什麼要在 `CEFContent` 再包一層，而不是讓 `Shell` 直接 `import CEFKit`：
/// 這是 M1 已經立好的邊界 —— 殼層只透過 `ContentSurface` 與這裡的查詢認識引擎，
/// 看不到 CEF 的型別。現在這層很薄，但 C1／C2 會把「每 tab 的 CPU 曲線」也
/// 接到這裡，那時它就不薄了；邊界要在還沒需要的時候先劃。
///
/// 全部都是唯讀查詢，內部有鎖，可以在任意執行緒呼叫。
public enum Observation {

    /// renderer 握手回報的 pid，按 CEF 的 `browser_id` 分組。
    ///
    /// 空字典有三種可能，必須用 `handshakeMessageCount` 分辨：
    /// 引擎未啟動、還沒有 renderer 報到、或者握手根本沒成立。
    public static var rendererPIDsByBrowser: [Int: [Int32]] {
        let snapshot = ScopeHandshakeSnapshot()
        var result: [Int: [Int32]] = [:]
        for (key, value) in snapshot {
            result[key.intValue] = value.map { $0.int32Value }.sorted()
        }
        return result
    }

    /// 收到的握手訊息總數。0 代表 renderer 從未報到。
    public static var handshakeMessageCount: Int {
        Int(ScopeHandshakeMessageCount())
    }

    /// browser id 兩邊不一致而被丟棄的訊息數。不是 0 就代表歸因有問題。
    public static var handshakeMismatchCount: Int {
        Int(ScopeHandshakeMismatchCount())
    }

    /// 清空映射表（診斷開始前用，避免上一輪的殘留令斷言假性通過）。
    public static func resetHandshake() {
        ScopeHandshakeReset()
    }

    /// 由映射表移除一個死掉的 pid。取樣器每 5 秒會做一次。
    public static func removePID(_ pid: Int32) {
        ScopeHandshakeRemovePID(pid)
    }

    /// 這支 binary 編進去的 CEF 版本（例：`156.0.14+g4fa4ab5+chromium-156.0.8078.48`）。
    ///
    /// 寫進匯出報告的 metadata：一份量測數字如果沒有記下量它的引擎版本，
    /// 半年後就只是一個無法比較的數字。
    public static var engineVersion: String {
        String(cString: ScopeEngineVersion())
    }
}
