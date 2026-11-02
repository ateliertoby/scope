#import <Foundation/Foundation.h>

// 一定要有 `extern "C"`：這個標頭會被 `.mm`（C++）與 Swift 兩邊看到。
// 少了它，`.mm` 裡的定義會用 C++ 的名字修飾（`_ScopeHandshakeSnapshot` 變成
// `__Z23ScopeHandshakeSnapshotv`），Swift 找的卻是 C 符號 —— 症狀是連結期
// 「Undefined symbols」而編譯完全沒有警告。實測撞過一次。
#ifdef __cplusplus
extern "C" {
#endif

NS_ASSUME_NONNULL_BEGIN

/// 觀測層的最小接縫（M2）。
///
/// 為什麼是 C 函式而不是 `ScopeEngine` 的 class method：這些查詢是「引擎目前的
/// 狀態」，不是某個物件的方法；而且稍後（C1／C2）要回傳的是固定大小的 C struct
/// 陣列（1Hz 取樣，用 `NSDictionary` 會穩定產生垃圾），那時更不可能塞進
/// `NSObject` 的介面。現在就用函式，之後只換回傳型別。
///
/// 全部可以在任意執行緒呼叫（內部有鎖），不會回呼 Swift。

/// renderer 握手回報的 pid，按 CEF 的 `browser_id` 分組。
///
/// `{ NSNumber(browserID): [NSNumber(pid), …] }`。空字典代表：
/// 引擎未啟動、尚未有 renderer 報到、或者握手根本沒有成立 —— 三者要由
/// `ScopeHandshakeMessageCount()` 分辨，不要把「沒有」當成「零」。
NSDictionary<NSNumber *, NSArray<NSNumber *> *> *ScopeHandshakeSnapshot(void);

/// 收到的握手訊息總數（monotonic）。等於 0 代表 renderer 從未報到。
NSInteger ScopeHandshakeMessageCount(void);

/// `browser_id` 兩邊不一致而被丟棄的訊息數（monotonic）。
///
/// 不是 0 就代表歸因有問題：renderer 認為自己服務的 browser 與我們手上的
/// 不是同一個。這種資料寧願丟掉，也不要歸到錯的 tab。
NSInteger ScopeHandshakeMismatchCount(void);

/// 清空映射表。診斷開始前呼叫，避免上一輪的殘留令斷言假性通過。
void ScopeHandshakeReset(void);

/// 由映射表移除一個 pid（進程已死）。
///
/// 一定要做：pid 會被系統重用。留著一個死掉的 pid，日後同一個號碼被別的進程
/// 拿到時，歸因就會悄悄接到錯的地方 —— 而所有數字看起來都合理。
void ScopeHandshakeRemovePID(int pid);

/// 忘掉一個 browser（分頁已關）。
///
/// 不做的話，地圖會隨著「開開關關」一直長大；而且同一個 bid 日後被重用時，
/// 舊的 pid 會殘留在新分頁的歸因裡。
void ScopeHandshakeForgetBrowser(int browserID);

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif
