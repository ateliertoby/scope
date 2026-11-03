// 網路記帳的固定環（M2 C2）。
//
// 三條設計限制：
//
// 1. **寫入端在 IO 執行緒。** 每個請求一次，所以這裡不能配置 Foundation 物件、
//    不能等鎖太久。固定佈局 + 一把 `std::mutex` 就夠。
// 2. **URL 一定要截斷。** 真實網址可以長過 8KB（data: URI、帶簽名的 CDN 連結）。
//    不截斷就等於讓遠端決定我們每個事件的記憶體用量。
// 3. **截斷要說出來。** `ScopeResourceFlagURLTruncated` 不是裝飾 —— 沒有它，
//    「最慢的一條」可能是一條被切掉一半、看起來正常的網址。

#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <vector>

#include "ResourceLedgerBridge.h"
#include "include/ScopeObservation.h"

namespace {

/// 環的容量。
///
/// 為什麼是 2048：排空是每秒一次，實測 5 個真實網站滿載時每秒最多幾十條；
/// 2048 給了約 30 倍餘裕。真的滿了會累加 `dropped`，而報告一定要印它 ——
/// 覆蓋最舊的而不出聲，會令「最慢 5 條」悄悄變成「最後 5 條」。
constexpr int kRingCapacity = 2048;

constexpr size_t kURLBytes = 512;
constexpr size_t kPartyBytes = 128;

struct Entry {
  int64_t sequence;
  int64_t transfer_bytes;
  double duration_ms;
  double ttfb_ms;
  int32_t browser_id;
  int32_t resource_type;
  int32_t http_status;
  int32_t flags;
  char first_party[kPartyBytes];
  char url[kURLBytes];
};

std::mutex &Mutex() {
  static std::mutex mutex;
  return mutex;
}

std::vector<Entry> &Ring() {
  static std::vector<Entry> ring(kRingCapacity);
  return ring;
}

int &Head() {
  static int head = 0;
  return head;
}

int &Count() {
  static int count = 0;
  return count;
}

/// 上一次排空的結果，供索引函式讀取。
std::vector<Entry> &Staging() {
  static std::vector<Entry> staging;
  return staging;
}

std::atomic<int64_t> g_sequence{0};
std::atomic<int64_t> g_dropped{0};
std::atomic<int64_t> g_started{0};
std::atomic<int64_t> g_completed{0};
std::atomic<int64_t> g_cancelled{0};

/// 複製字串到固定緩衝，回傳「有沒有被截斷」。
int32_t CopyTruncated(char *destination, size_t capacity, const char *source) {
  if (source == nullptr) {
    destination[0] = '\0';
    return 0;
  }
  const size_t length = strlen(source);
  const size_t copy = length < capacity - 1 ? length : capacity - 1;
  memcpy(destination, source, copy);
  destination[copy] = '\0';
  return length > copy ? 1 : 0;
}

Entry &At(int index) {
  return Staging()[static_cast<size_t>(index)];
}

bool IndexValid(int index) {
  return index >= 0 && static_cast<size_t>(index) < Staging().size();
}

}  // namespace

extern "C" {

void ScopeResourceNoteStarted(void) {
  g_started.fetch_add(1, std::memory_order_relaxed);
}

void ScopeResourceNoteCancelled(void) {
  g_cancelled.fetch_add(1, std::memory_order_relaxed);
}

void ScopeResourceRecord(int browserID,
                         int resourceType,
                         const char *url,
                         const char *firstParty,
                         int64_t transferBytes,
                         double durationMs,
                         double ttfbMs,
                         int httpStatus) {
  Entry entry{};
  entry.sequence = g_sequence.fetch_add(1, std::memory_order_relaxed) + 1;
  entry.transfer_bytes = transferBytes;
  entry.duration_ms = durationMs;
  entry.ttfb_ms = ttfbMs;
  entry.browser_id = browserID;
  entry.resource_type = resourceType;
  entry.http_status = httpStatus;
  entry.flags = CopyTruncated(entry.url, kURLBytes, url);
  CopyTruncated(entry.first_party, kPartyBytes, firstParty);

  {
    std::lock_guard<std::mutex> lock(Mutex());
    std::vector<Entry> &ring = Ring();
    if (Count() == kRingCapacity) {
      // 滿了：覆蓋最舊的（head），並把 head 推前。
      ring[static_cast<size_t>(Head())] = entry;
      Head() = (Head() + 1) % kRingCapacity;
      g_dropped.fetch_add(1, std::memory_order_relaxed);
    } else {
      const int tail = (Head() + Count()) % kRingCapacity;
      ring[static_cast<size_t>(tail)] = entry;
      ++Count();
    }
  }
  g_completed.fetch_add(1, std::memory_order_relaxed);
}

int ScopeResourceRingCapacity(void) {
  return kRingCapacity;
}

int ScopeResourceDrain(int capacity) {
  if (capacity <= 0) {
    return 0;
  }
  std::lock_guard<std::mutex> lock(Mutex());
  std::vector<Entry> &ring = Ring();
  std::vector<Entry> &staging = Staging();
  const int take = Count() < capacity ? Count() : capacity;
  staging.clear();
  staging.reserve(static_cast<size_t>(take));
  for (int i = 0; i < take; ++i) {
    staging.push_back(ring[static_cast<size_t>((Head() + i) % kRingCapacity)]);
  }
  Head() = (Head() + take) % kRingCapacity;
  Count() -= take;
  return take;
}

int64_t ScopeResourceSequenceAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).sequence : 0;
}

int64_t ScopeResourceBytesAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).transfer_bytes : -1;
}

double ScopeResourceTTFBMsAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).ttfb_ms : -1;
}

double ScopeResourceDurationMsAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).duration_ms : 0;
}

int32_t ScopeResourceBrowserAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).browser_id : -1;
}

int32_t ScopeResourceTypeAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).resource_type : -1;
}

int32_t ScopeResourceStatusAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).http_status : 0;
}

int32_t ScopeResourceFlagsAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).flags : 0;
}

const char *ScopeResourceURLAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).url : "";
}

const char *ScopeResourceFirstPartyAt(int index) {
  std::lock_guard<std::mutex> lock(Mutex());
  return IndexValid(index) ? At(index).first_party : "";
}

int64_t ScopeResourceDroppedCount(void) {
  return g_dropped.load(std::memory_order_relaxed);
}

int64_t ScopeResourceStartedCount(void) {
  return g_started.load(std::memory_order_relaxed);
}

int64_t ScopeResourceCompletedCount(void) {
  return g_completed.load(std::memory_order_relaxed);
}

int64_t ScopeResourceCancelledCount(void) {
  return g_cancelled.load(std::memory_order_relaxed);
}

void ScopeResourceReset(void) {
  std::lock_guard<std::mutex> lock(Mutex());
  Head() = 0;
  Count() = 0;
  Staging().clear();
  g_sequence.store(0, std::memory_order_relaxed);
  g_dropped.store(0, std::memory_order_relaxed);
  g_started.store(0, std::memory_order_relaxed);
  g_completed.store(0, std::memory_order_relaxed);
  g_cancelled.store(0, std::memory_order_relaxed);
}

}  // extern "C"
