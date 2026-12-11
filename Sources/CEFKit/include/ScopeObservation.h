#import <Foundation/Foundation.h>

// 必須有 `extern "C"`：否則 `.mm` 的定義會用 C++ 名字修飾，Swift 連結時才出現 Undefined symbols。
#ifdef __cplusplus
extern "C" {
#endif

NS_ASSUME_NONNULL_BEGIN

/// 觀測層的 C 介面。全部可以在任意執行緒呼叫（內部有鎖），不會回呼 Swift。

/// renderer 握手回報的 pid：`{ browserID: [pid, …] }`。
/// 空字典不等於「沒有 renderer」，要用 `ScopeHandshakeMessageCount()` 分辨握手有沒有成立。
NSDictionary<NSNumber *, NSArray<NSNumber *> *> *ScopeHandshakeSnapshot(void);

/// 收到的握手訊息總數（monotonic）。0 代表 renderer 從未報到。
NSInteger ScopeHandshakeMessageCount(void);

/// 因 `browser_id` 兩邊不一致而丟棄的訊息數（monotonic）。不是 0 就代表歸因有問題。
NSInteger ScopeHandshakeMismatchCount(void);

/// 診斷開始前呼叫，避免上一輪的殘留令斷言假性通過。
void ScopeHandshakeReset(void);

/// 移除已死進程的 pid。pid 會被系統重用，留著會歸因到錯的進程。
void ScopeHandshakeRemovePID(int pid);

/// 分頁關閉時呼叫，避免映射表一直長大、以及 browser id 重用時殘留舊 pid。
void ScopeHandshakeForgetBrowser(int browserID);

// MARK: - 網路記帳

/// 一條已完成的請求：先 `ScopeResourceDrain` 到內部緩衝，再用索引取值。
/// 不公開 struct 佈局，因為 Swift 會把 `char url[512]` 匯入成 512 個元素的 tuple。

/// 滿了就丟最舊的並累加 `ScopeResourceDroppedCount()`。
int ScopeResourceRingCapacity(void);

/// 把最多 `capacity` 條事件搬到內部緩衝，回傳條數。內容保留到下一次呼叫為止。
int ScopeResourceDrain(int capacity);

/// 以下索引函式只對上一次 `ScopeResourceDrain` 的結果有效。越界回預設值，不 crash。
int64_t ScopeResourceSequenceAt(int index);
int64_t ScopeResourceBytesAt(int index);      // -1 = 未知（不是 0）
double ScopeResourceDurationMsAt(int index);

/// 由開始載入到收到回應標頭的時間。-1 代表沒有收到標頭（快取、連線失敗）。
double ScopeResourceTTFBMsAt(int index);
int32_t ScopeResourceBrowserAt(int index);
int32_t ScopeResourceTypeAt(int index);       // cef_resource_type_t 原值
int32_t ScopeResourceStatusAt(int index);
int32_t ScopeResourceFlagsAt(int index);
const char *ScopeResourceURLAt(int index);
const char *ScopeResourceFirstPartyAt(int index);

enum {
  /// URL 超過緩衝長度被截斷。
  ScopeResourceFlagURLTruncated = 1 << 0,
};

/// 因為環滿而被丟棄的事件數（monotonic）。不是 0 就代表排行可能不完整。
int64_t ScopeResourceDroppedCount(void);

/// 編譯期的 `CEF_VERSION`，不是執行期載入的 framework 版本。
const char *ScopeEngineVersion(void);

/// 重定向只算一次。
int64_t ScopeResourceStartedCount(void);

/// 包含成功與失敗，不含取消。
int64_t ScopeResourceCompletedCount(void);

/// 被取消的請求數（導航打斷、`window.stop()`、使用者按停）。
int64_t ScopeResourceCancelledCount(void);

/// 清空環與所有計數器。
void ScopeResourceReset(void);

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif
