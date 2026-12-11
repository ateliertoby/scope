import CEFKit

/// 觀測層對殼層的介面，令 `Shell` 不必 import `CEFKit`。內部有鎖，可以在任意執行緒呼叫。
public enum Observation {

    /// renderer 握手回報的 pid，按 CEF 的 `browser_id` 分組。
    /// 空字典不等於「沒有 renderer」，要用 `handshakeMessageCount` 分辨握手有沒有成立。
    public static var rendererPIDsByBrowser: [Int: [Int32]] {
        let snapshot = ScopeHandshakeSnapshot()
        var result: [Int: [Int32]] = [:]
        for (key, value) in snapshot {
            result[key.intValue] = value.map { $0.int32Value }.sorted()
        }
        return result
    }

    /// 0 代表 renderer 從未報到。
    public static var handshakeMessageCount: Int {
        Int(ScopeHandshakeMessageCount())
    }

    /// 因 browser id 兩邊不一致而丟棄的訊息數。不是 0 就代表歸因有問題。
    public static var handshakeMismatchCount: Int {
        Int(ScopeHandshakeMismatchCount())
    }

    /// 診斷開始前用，避免上一輪的殘留令斷言假性通過。
    public static func resetHandshake() {
        ScopeHandshakeReset()
    }

    /// 由映射表移除一個死掉的 pid（pid 會被系統重用）。
    public static func removePID(_ pid: Int32) {
        ScopeHandshakeRemovePID(pid)
    }

    /// 編譯期的 CEF 版本（例：`156.0.14+g4fa4ab5+chromium-156.0.8078.48`）。
    public static var engineVersion: String {
        String(cString: ScopeEngineVersion())
    }
}
