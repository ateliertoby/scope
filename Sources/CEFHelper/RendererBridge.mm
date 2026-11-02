// renderer 側的握手。
//
// 這支檔案回答 M2 唯一的架構問題：**CEF 不告訴 browser 進程「這個 tab 的
// renderer 是邊個 pid」**（156 的 include/ 完全沒有這類 API，見 docs/plans/M2.md §1）。
// 所以要反過來 —— renderer 自己知道 `getpid()`，也知道自己服務哪個
// `CefBrowser`，兩者一起送回去，browser 側就有權威的 `browser_id → pid` 映射。
//
// 為什麼放在 helper 而不是 CEFKit：這是**只有 renderer 進程**才會執行的程式碼。
// helper 那支 binary 同時也是 GPU／network／alerts 進程的入口，而 CEF 只會在
// renderer 進程呼叫 `GetRenderProcessHandler()`。把它留在 helper 內，主 app
// 那邊完全不需要知道握手的存在（也不會有第二份 `IMPLEMENT_REFCOUNTING`）。
//
// 除錯方式：`touch /tmp/scope-handshake-on` 之後再開 app，握手會 append 到
// `/tmp/scope-handshake.log`。用檔案而不是環境變數，因為 Chromium 啟動子進程時
// 的環境由它自己決定，不能假設我們設的變數會傳下去（M1 已實測）。

#import <Foundation/Foundation.h>

#include <unistd.h>

#include <cstdarg>
#include <cstdio>
#include <mutex>
#include <string>

#include "include/cef_app.h"
#include "include/cef_load_handler.h"
#include "include/cef_process_message.h"
#include "include/cef_render_process_handler.h"
#include "include/cef_values.h"
#include "include/wrapper/cef_helpers.h"

namespace {

constexpr char kLogPath[] = "/tmp/scope-handshake.log";
constexpr char kSentinelPath[] = "/tmp/scope-handshake-on";

/// 只寫檔，不寫 stdout：renderer 的 stdout 不會回到我們的終端機
/// （CEF 把它接到自己的 log 機制），寫了也看不到。
///
/// `enabled` 只查一次（`std::once_flag`）：每個 frame 建立 context 都會經過
/// 這裡，真的每個 context 都 `access()` 一次是沒必要的 syscall。
bool LogEnabled() {
  static std::once_flag once;
  static bool enabled = false;
  std::call_once(once, [] { enabled = access(kSentinelPath, F_OK) == 0; });
  return enabled;
}

std::mutex &LogMutex() {
  static std::mutex mutex;
  return mutex;
}

void Append(const char *format, ...) {
  if (!LogEnabled()) {
    return;
  }
  std::lock_guard<std::mutex> lock(LogMutex());
  FILE *file = fopen(kLogPath, "a");
  if (file == nullptr) {
    return;
  }
  va_list args;
  va_start(args, format);
  vfprintf(file, format, args);
  va_end(args);
  fputc('\n', file);
  fclose(file);
}

/// 送一則握手訊息回 browser。
///
/// **`CefFrame::SendProcessMessage` 沒有回傳值**（156 的簽名是 `void`），所以
/// 「有沒有送到」只能靠 frame 是否有效來判斷。這也是為什麼 C0 的斷言要同時看
/// 兩邊：renderer 這邊記錄「我送出了」，browser 那邊記錄「我收到了」，兩者
/// 對不上就代表訊息在半路消失（例如 browser 那側的 client 已經放掉）。
bool SendHello(CefRefPtr<CefFrame> frame,
               const char *kind,
               const CefString &frameIdentifier,
               bool isMain) {
  if (frame == nullptr || !frame->IsValid()) {
    return false;
  }
  CefRefPtr<CefProcessMessage> message =
      CefProcessMessage::Create("scope.renderer.hello");
  CefRefPtr<CefListValue> args = message->GetArgumentList();
  args->SetInt(0, static_cast<int>(getpid()));
  args->SetInt(1, frame->GetBrowser() != nullptr ? frame->GetBrowser()->GetIdentifier() : -1);
  args->SetString(2, kind);
  args->SetString(3, frameIdentifier);
  args->SetBool(4, isMain);
  frame->SendProcessMessage(PID_BROWSER, message);
  return true;
}

class ScopeRenderLoadHandler : public CefLoadHandler {
 public:
  /// 載入完成時重送握手。
  ///
  /// 為什麼需要重送：C0 實測看到 CEF log 有
  /// `SendProcessMessage sent to detached frame … will be ignored` ——
  /// frame 在 context 建立的那一刻可能已經被換掉了，訊息就靜靜消失。
  /// 載入完成時 main frame 一定還在，是最穩的重送時機。
  void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                 CefRefPtr<CefFrame> frame,
                 int httpStatusCode) override {
    if (frame == nullptr || !frame->IsMain()) {
      return;
    }
    const bool sent = SendHello(frame, "load-end", frame->GetIdentifier(), true);
    Append("load-end pid=%d browser=%d sent=%d", static_cast<int>(getpid()),
           browser != nullptr ? browser->GetIdentifier() : -1, sent ? 1 : 0);
  }

 private:
  IMPLEMENT_REFCOUNTING(ScopeRenderLoadHandler);
};

class ScopeRenderProcessHandler : public CefRenderProcessHandler {
 public:
  /// renderer 進程第一次為某個 browser 建立時的時機。
  ///
  /// 理論上最早、最省，但 main frame 未必已存在 —— 所以這裡同時記錄
  /// 「送得出去」與「frame 是 null 還是空 identifier」，讓 C0 用證據判斷
  /// 該不該改用 `OnContextCreated`。
  void OnBrowserCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDictionaryValue> extra_info) override {
    const int browserID = browser != nullptr ? browser->GetIdentifier() : -1;
    CefRefPtr<CefFrame> mainFrame =
        browser != nullptr ? browser->GetMainFrame() : nullptr;
    bool sent = false;
    CefString identifier;
    if (mainFrame != nullptr) {
      identifier = mainFrame->GetIdentifier();
      sent = SendHello(mainFrame, "created", identifier, true);
    }
    Append("created pid=%d browser=%d mainframe=%s idlen=%zu sent=%d",
           static_cast<int>(getpid()), browserID,
           mainFrame == nullptr ? "null" : "yes",
           identifier.ToString().size(), sent ? 1 : 0);
  }

  /// 每個 frame 的 JS context 建立時。main frame 與 iframe 都會到這裡，
  /// 而 OOPIF 的 frame 會在**另一個** renderer 進程到 —— 那正是我們想要的行為：
  /// 一個 tab 的多個進程都會報上同一個 browser id。
  void OnContextCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefV8Context> context) override {
    if (frame == nullptr) {
      return;
    }
    const bool isMain = frame->IsMain();
    const CefString identifier = frame->GetIdentifier();
    const bool sent = SendHello(frame, isMain ? "context-main" : "context-frame",
                                identifier, isMain);
    Append("context pid=%d browser=%d main=%d idlen=%zu sent=%d",
           static_cast<int>(getpid()),
           browser != nullptr ? browser->GetIdentifier() : -1,
           isMain ? 1 : 0, identifier.ToString().size(), sent ? 1 : 0);
  }

  /// renderer 側的 load handler。CEF 只在 renderer 進程會問這個。
  CefRefPtr<CefLoadHandler> GetLoadHandler() override {
    if (loadHandler_ == nullptr) {
      loadHandler_ = new ScopeRenderLoadHandler();
    }
    return loadHandler_;
  }

  void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
    Append("destroyed pid=%d browser=%d", static_cast<int>(getpid()),
           browser != nullptr ? browser->GetIdentifier() : -1);
  }

 private:
  CefRefPtr<CefLoadHandler> loadHandler_;
  IMPLEMENT_REFCOUNTING(ScopeRenderProcessHandler);
};

class ScopeRendererApp : public CefApp {
 public:
  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override {
    if (handler_ == nullptr) {
      handler_ = new ScopeRenderProcessHandler();
    }
    return handler_;
  }

 private:
  CefRefPtr<CefRenderProcessHandler> handler_;
  IMPLEMENT_REFCOUNTING(ScopeRendererApp);
};

}  // namespace

/// 給 `main.mm` 用：這個 app 交給 `CefExecuteProcess` 之後就由 CEF 持有，
/// 故意不回傳所有權（進程活多久它就活多久）。
CefRefPtr<CefApp> ScopeCreateRendererApp() {
  return new ScopeRendererApp();
}
