// renderer 側的握手：CEF 不向 browser 進程提供 renderer 的 OS pid，所以由 renderer 主動送回
// `getpid()` 與 browser id。除錯：`touch /tmp/scope-handshake-on` 後 log 寫到 `/tmp/scope-handshake.log`
// （用檔案而不是環境變數：Chromium 不保證把環境變數傳給子進程）。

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

/// sentinel 只查一次。log 只寫檔，因為 renderer 的 stdout 不會回到終端機。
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

/// 送一則握手訊息回 browser。`SendProcessMessage` 沒有回傳值，回 true 只代表已送出，不代表送達。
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
  /// 重送握手：context 建立時的 frame 可能已 detached，訊息會被靜靜丟棄；載入完成時 main frame 一定還在。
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
  /// 最早的握手時機，但 main frame 未必已存在，所以 `OnContextCreated` 會再送。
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

  /// main frame 與 iframe 都會到這裡；OOPIF 會在另一個 renderer 進程以同一個 browser id 報到。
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

/// 給 `main.mm` 用；交給 `CefExecuteProcess` 之後由 CEF 持有。
CefRefPtr<CefApp> ScopeCreateRendererApp() {
  return new ScopeRendererApp();
}
