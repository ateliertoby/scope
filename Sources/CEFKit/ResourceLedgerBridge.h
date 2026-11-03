// 只給引擎內部用的記錄函式（公開介面在 include/ScopeObservation.h）。
//
// 為什麼分開：`ScopeResourceRecord` 由 `ScopeBrowserView.mm` 的 resource handler
// 在 **IO 執行緒**呼叫，它的參數是 CEF 的 `CefString` 轉出來的 `const char *`，
// 不是給 Swift 用的。把它放進公開標頭只會令人（將來的我）以為可以隨處呼叫。

#ifndef SCOPE_RESOURCE_LEDGER_BRIDGE_H
#define SCOPE_RESOURCE_LEDGER_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 一則請求完成。`transfer_bytes` 傳 -1 代表「不知道」，不要傳 0。
///
/// `ttfbMs` 傳 -1 代表「沒有收到回應標頭」（快取命中、連線失敗）。
void ScopeResourceRecord(int browserID,
                         int resourceType,
                         const char *url,
                         const char *firstParty,
                         int64_t transferBytes,
                         double durationMs,
                         double ttfbMs,
                         int httpStatus);

/// 一則請求開始（`OnBeforeResourceLoad` 第一次被呼叫，即排除重定向的重入）。
void ScopeResourceNoteStarted(void);

/// 一則請求被取消（導航打斷等）。
void ScopeResourceNoteCancelled(void);

#ifdef __cplusplus
}
#endif

#endif  // SCOPE_RESOURCE_LEDGER_BRIDGE_H
