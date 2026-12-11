// 只給引擎內部用的記錄函式，由 resource handler 在 IO 執行緒呼叫。公開介面在 include/ScopeObservation.h。

#ifndef SCOPE_RESOURCE_LEDGER_BRIDGE_H
#define SCOPE_RESOURCE_LEDGER_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// `transferBytes` 傳 -1 代表未知（不是 0）；`ttfbMs` 傳 -1 代表沒有收到回應標頭（快取命中、連線失敗）。
void ScopeResourceRecord(int browserID,
                         int resourceType,
                         const char *url,
                         const char *firstParty,
                         int64_t transferBytes,
                         double durationMs,
                         double ttfbMs,
                         int httpStatus);

/// `OnBeforeResourceLoad` 第一次被呼叫時記一次，排除重定向的重入。
void ScopeResourceNoteStarted(void);

void ScopeResourceNoteCancelled(void);

#ifdef __cplusplus
}
#endif

#endif  // SCOPE_RESOURCE_LEDGER_BRIDGE_H
