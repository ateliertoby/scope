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

// MARK: - 網路記帳（C2）

/// 一條已完成的請求。**刻意不在標頭裡公開 struct 佈局。**
///
/// 原因不是怕被看見，而是 Swift 匯入 C struct 的 `char url[512]` 會變成一個
/// 512 個 `CChar` 的 tuple —— 取字串要 `withUnsafePointer` 再轉指標，寫錯一次
/// 就是靜靜讀到半條字串。改用「先排空到內部緩衝，再用索引取值」的介面：
/// Swift 那邊只見到 Int 與 `UnsafePointer<CChar>`，沒有佈局可以弄錯。
///
/// 寫入端在 **IO 執行緒**（每個請求一次），讀取端在背景佇列（每秒一次），
/// 兩邊用一把鎖；所有函式都可以在任意執行緒呼叫。

/// 環的容量（條）。滿了就丟最舊的並累加 `ScopeResourceDroppedCount()`。
int ScopeResourceRingCapacity(void);

/// 把最多 `capacity` 條事件搬到內部緩衝，回傳條數。0 代表沒有新事件。
///
/// 回傳的事件會保留到**下一次呼叫**為止，之後才由索引函式讀取。
int ScopeResourceDrain(int capacity);

/// 以下索引函式只對上一次 `ScopeResourceDrain` 的結果有效。索引越界回 0／空字串，
/// 不 crash —— 診斷碼寫錯不應該令 app 死掉而看起來像產品壞了。
int64_t ScopeResourceSequenceAt(int index);
int64_t ScopeResourceBytesAt(int index);      // -1 = 未知（不是 0）
double ScopeResourceDurationMsAt(int index);

/// 由開始載入到**收到回應標頭**的時間。-1 代表沒有收到標頭（快取、連線失敗）。
///
/// 為什麼要與 `DurationMs` 分開：對主文件而言，`DurationMs` 是「整份文件被讀完」，
/// 那幾乎等於整頁載入時間；`TTFB` 才是「伺服器幾時開始回應」。只有一個數字時，
/// 「6.3 秒的 document」分不出是「伺服器慢」還是「頁面大／連線擠」——
/// 而兩種要採取的行動完全不同。（C2 實測撞到，2026-11-03。）
double ScopeResourceTTFBMsAt(int index);
int32_t ScopeResourceBrowserAt(int index);
int32_t ScopeResourceTypeAt(int index);       // cef_resource_type_t 原值
int32_t ScopeResourceStatusAt(int index);
int32_t ScopeResourceFlagsAt(int index);
const char *ScopeResourceURLAt(int index);
const char *ScopeResourceFirstPartyAt(int index);

/// `ScopeResourceFlagsAt` 的位元。
enum {
  /// URL 超過緩衝長度被截斷。**一定要顯示** —— 否則「最慢的那條」可能是
  /// 一條看起來正常但被切掉一半的網址。
  ScopeResourceFlagURLTruncated = 1 << 0,
};

/// 因為環滿而被丟棄的事件數（monotonic）。
///
/// 不是 0 就代表「最慢 5 條」可能只是「最後 5 條」，報告裡一定要印出來。
int64_t ScopeResourceDroppedCount(void);

/// 這支 binary 編進去的 CEF 版本（`CEF_VERSION`，編譯期常數）。
///
/// 為什麼不從 framework 的 Info.plist 讀：那份文件講的是「載入了什麼」，
/// 而報告要講的是「這份程式碼是對著哪個版本編的」。兩者在升級 CEF 之後
/// 會短暫不一致，而那種時候正是最需要知道真相的時候。
const char *ScopeEngineVersion(void);

/// 已開始載入的請求數（`OnBeforeResourceLoad` 第一次被呼叫）。
int64_t ScopeResourceStartedCount(void);

/// 已完成的請求數（只算成功與失敗，取消的不算）。
int64_t ScopeResourceCompletedCount(void);

/// 被取消的請求數（導航打斷、`window.stop()`、使用者按停）。
///
/// 分開數：把它們當成「0 bytes 的正常請求」會令平均值與排行都失真。
int64_t ScopeResourceCancelledCount(void);

/// 清空環與所有計數器。診斷開始前呼叫，避免上一輪的殘留令斷言假性通過。
void ScopeResourceReset(void);

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif
