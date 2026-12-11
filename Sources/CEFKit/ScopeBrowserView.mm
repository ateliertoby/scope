#import "ScopeCEF.h"
#import "ScopeObservation.h"

#include <map>
#include <string>

#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_find_handler.h"
#include "include/cef_focus_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_parser.h"
#include "include/cef_process_message.h"
#include "include/cef_registration.h"
#include "include/cef_request.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_response.h"
#include "include/cef_string_visitor.h"
#include "include/cef_values.h"
#include "include/wrapper/cef_helpers.h"

#include "ResourceLedgerBridge.h"

#include <atomic>
#include <chrono>
#include <map>
#include <mutex>
#include <set>
#include <string>

/// 定義在 `ScopeEngine.mm`。
extern std::atomic<int> g_rendererTerminations;

// MARK: - 選單情境的鍵

NSString *const ScopeContextMenuKeyLinkURL = @"linkURL";
NSString *const ScopeContextMenuKeyImageURL = @"imageURL";
NSString *const ScopeContextMenuKeyX = @"x";
NSString *const ScopeContextMenuKeyY = @"y";

// Swift 的 `ContextMenuCommand` 寫死 26501–26505（它看不到 CEF 標頭），在編譯期鎖住這個假設。
static_assert(MENU_ID_USER_FIRST == 26500,
              "CEF 的 user 命令區間起點變了 —— 同步改 ContextMenuCommand 的 rawValue");
static_assert(MENU_ID_USER_FIRST + 5 <= MENU_ID_USER_LAST,
              "ContextMenuCommand.inspectElement（26505）超出 CEF 的 user 區間");

// MARK: - 小工具

static NSString *NSStringFromCef(const CefString &value) {
  if (value.empty()) {
    return @"";
  }
  const std::string utf8 = value.ToString();
  NSString *result = [NSString stringWithUTF8String:utf8.c_str()];
  // 無效的 UTF-8 會回 nil。
  return result != nil ? result : @"";
}

/// `ERR_ABORTED` 是良性的：按停止或換頁取消舊請求都會收到它。
static BOOL IsBenignLoadError(int errorCode) {
  return errorCode == -3 /* ERR_ABORTED */;
}

/// `SCOPE_CEF_TRACE=1` 時把建立流程印到 stderr。`CreateBrowser` 失敗時不會報錯，只能靠這個追蹤。
static BOOL TraceEnabled() {
  static BOOL enabled = NO;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const char *value = getenv("SCOPE_CEF_TRACE");
    enabled = value != nullptr && strcmp(value, "0") != 0;
  });
  return enabled;
}

#define SCOPETRACE(...)                       \
  do {                                        \
    if (TraceEnabled()) {                     \
      fprintf(stderr, "[cef-trace] " __VA_ARGS__); \
      fprintf(stderr, "\n");                  \
    }                                         \
  } while (0)

// MARK: - 握手（browser 側）

/// `browser_id` → 回報過的 pid。多對多：一個 tab 可有多個 pid（OOPIF），同 site 的 tab 可共用一個 pid。
namespace {

std::mutex &HandshakeMutex() {
  static std::mutex mutex;
  return mutex;
}

std::map<int, std::set<int>> &HandshakeTable() {
  static std::map<int, std::set<int>> table;
  return table;
}

std::atomic<int> g_helloMessages{0};
std::atomic<int> g_helloMismatches{0};

/// 與 renderer 側共用同一個 sentinel 檔。
bool HandshakeLogEnabled() {
  static bool enabled = NO;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    enabled = access("/tmp/scope-handshake-on", F_OK) == 0;
  });
  return enabled;
}

void HandshakeLog(NSString *line) {
  if (!HandshakeLogEnabled()) {
    return;
  }
  static std::mutex logMutex;
  std::lock_guard<std::mutex> lock(logMutex);
  FILE *file = fopen("/tmp/scope-handshake.log", "a");
  if (file == nullptr) {
    return;
  }
  fprintf(file, "browser %s\n", line.UTF8String);
  fclose(file);
}

}  // namespace

// MARK: - view 的內部介面
// 必須放在 ScopeClient 之前：client 會在 CEF 回呼裡直接叫這些方法。

@interface ScopeBrowserView ()
- (void)cefDidCreateBrowser;
- (void)cefDidCloseBrowser;
- (void)cefDidStartLoading;
- (void)cefDidFinishLoading;
- (void)cefDidChangeTitle:(NSString *)title;
- (void)cefDidChangeURL:(NSString *)url;
- (void)cefDidFailLoadWithMessage:(NSString *)message;
- (void)cefRendererTerminatedWithStatus:(NSInteger)status
                              errorCode:(NSInteger)errorCode
                                message:(NSString *)message;
- (CefRefPtr<CefBrowser>)browser;
- (void)scheduleViewTeardown;
/// `console.log('SCOPE:<token>:<payload>')` 的回程。
- (void)cefProbeResult:(NSString *)message;
- (void)cefDevToolsMethodResult:(int)messageID resultJSON:(nullable NSString *)json;
- (void)cefDevToolsAgentDetached;
- (void)cefShowJSDialogOfType:(NSInteger)type
                      message:(NSString *)message
                  defaultText:(NSString *)defaultText
                     callback:(CefRefPtr<CefJSDialogCallback>)callback;
/// 導航取消了對話盒（`OnResetDialogState`）。
- (void)cefResetJSDialogState;
/// 對話盒的 sheet 結束了（使用者按按鈕，或 `endSheet`）。
- (void)cefFinishJSDialogWithSuccess:(BOOL)success input:(NSString *)input;
- (void)cefRequestsFocus;
- (NSArray<NSDictionary<NSString *, id> *> *)cefContextMenuItemsForContext:
    (NSDictionary<NSString *, id> *)context;
- (BOOL)cefPerformContextMenuCommand:(NSInteger)command
                             context:(NSDictionary<NSString *, id> *)context;
- (BOOL)cefOpenURLInNewTab:(NSString *)url foreground:(BOOL)foreground;
- (void)cefDidFindWithIdentifier:(NSInteger)identifier
                           count:(NSInteger)count
                     activeMatch:(NSInteger)activeMatchOrdinal
                           final:(BOOL)finalUpdate;
/// 回 nil 代表取消下載。
- (NSString *)cefDestinationForDownload:(uint32_t)downloadID
                          suggestedName:(NSString *)suggestedName
                                    url:(NSString *)url;
/// 同時保存取消用的回呼。
- (void)cefDidUpdateDownload:(uint32_t)downloadID
                 currentPath:(NSString *)currentPath
               receivedBytes:(int64_t)receivedBytes
                  totalBytes:(int64_t)totalBytes
                       speed:(int64_t)speed
                    isActive:(BOOL)isActive
                  isComplete:(BOOL)isComplete
                  isCanceled:(BOOL)isCanceled
                    callback:(CefRefPtr<CefDownloadItemCallback>)callback;
@end

// MARK: - 網路記帳 handler（IO 執行緒）

/// 每個請求一個實例（`GetResourceRequestHandler` 每個請求呼叫一次），所以開始時間直接存在實例裡。
class ScopeResourceRecorder : public CefResourceRequestHandler {
 public:
  ScopeResourceRecorder(int browserID, int resourceType,
                        const CefString &url, const CefString &firstParty)
      : browser_id_(browserID),
        resource_type_(resourceType),
        url_(url.ToString()),
        first_party_(firstParty.ToString()) {}

  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                   CefRefPtr<CefFrame> frame,
                                   CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback> callback) override {
    // 重定向時會重入：每次重設開始時間（duration 只算最後一段），但開始只數一次。
    started_ = std::chrono::steady_clock::now();
    if (!counted_start_) {
      counted_start_ = true;
      ScopeResourceNoteStarted();
    }
    return RV_CONTINUE;
  }

  /// 記錄 TTFB。回 false 代表沒有改動 response。
  bool OnResourceResponse(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefRequest> request,
                          CefRefPtr<CefResponse> response) override {
    if (!got_response_) {
      got_response_ = true;
      ttfb_ms_ = std::chrono::duration<double, std::milli>(
                     std::chrono::steady_clock::now() - started_).count();
    }
    return false;
  }

  void OnResourceLoadComplete(CefRefPtr<CefBrowser> browser,
                              CefRefPtr<CefFrame> frame,
                              CefRefPtr<CefRequest> request,
                              CefRefPtr<CefResponse> response,
                              URLRequestStatus status,
                              int64_t received_content_length) override {
    // 取消的請求分開數，不當成 0 bytes 的正常請求。
    if (status == UR_CANCELED) {
      ScopeResourceNoteCancelled();
      return;
    }
    const auto elapsed = std::chrono::steady_clock::now() - started_;
    const double milliseconds =
        std::chrono::duration<double, std::milli>(elapsed).count();
    // 重定向後 request 的 URL 才是最終網址。
    std::string url =
        request != nullptr ? request->GetURL().ToString() : std::string();
    if (url.empty()) {
      url = url_;
    }
    const int status_code = response != nullptr ? response->GetStatus() : 0;
    // 快取命中時 received_content_length 是 0（量到 0）；負值才代表未知。
    ScopeResourceRecord(browser_id_, resource_type_, url.c_str(),
                        first_party_.c_str(), received_content_length,
                        milliseconds, got_response_ ? ttfb_ms_ : -1.0,
                        status_code);
  }

 private:
  const int browser_id_;
  const int resource_type_;
  const std::string url_;
  const std::string first_party_;
  std::chrono::steady_clock::time_point started_ =
      std::chrono::steady_clock::now();
  bool counted_start_ = false;
  /// 重定向會令 `OnResourceResponse` 多次觸發；只記第一次。
  bool got_response_ = false;
  double ttfb_ms_ = -1;

  IMPLEMENT_REFCOUNTING(ScopeResourceRecorder);
};

/// 把 `CefContextMenuParams` 攤平成字典。
/// `GetSourceUrl()` 是任何媒體元素的來源，要先確認 media type 是圖片。
static NSDictionary<NSString *, id> *ContextFromParams(
    CefRefPtr<CefContextMenuParams> params) {
  if (params == nullptr) {
    return nil;
  }
  NSMutableDictionary<NSString *, id> *context = [NSMutableDictionary dictionaryWithCapacity:4];
  context[ScopeContextMenuKeyX] = @(params->GetXCoord());
  context[ScopeContextMenuKeyY] = @(params->GetYCoord());
  if (!params->GetLinkUrl().empty()) {
    context[ScopeContextMenuKeyLinkURL] = NSStringFromCef(params->GetLinkUrl());
  }
  if (params->GetMediaType() == CM_MEDIATYPE_IMAGE && !params->GetSourceUrl().empty()) {
    context[ScopeContextMenuKeyImageURL] = NSStringFromCef(params->GetSourceUrl());
  }
  return context;
}

// MARK: - Client（CefClient + 六個 handler）

/// 一個 browser 一個 client。只持有 view 的 weak 引用：browser 由 CEF 管理，view 由 `CEFSurface` 管理，任何一方都可能先消失。
class ScopeClient : public CefClient,
                    public CefLifeSpanHandler,
                    public CefLoadHandler,
                    public CefDisplayHandler,
                    public CefFocusHandler,
                    public CefRequestHandler,
                    public CefContextMenuHandler,
                    public CefFindHandler,
                    public CefDownloadHandler,
                    public CefJSDialogHandler {
 public:
  explicit ScopeClient(ScopeBrowserView *view) : view_(view) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }

  // --- CefClient ---

  /// 接收 renderer 的握手（見 `Sources/CEFHelper/RendererBridge.mm`）。回 true 代表已認領這則訊息。
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override {
    CEF_REQUIRE_UI_THREAD();
    if (source_process != PID_RENDERER || message == nullptr) {
      return false;
    }
    if (message->GetName().ToString() != "scope.renderer.hello") {
      return false;
    }

    CefRefPtr<CefListValue> args = message->GetArgumentList();
    if (args == nullptr || args->GetSize() < 5) {
      return false;
    }
    const int pid = args->GetInt(0);
    const int claimedBrowserID = args->GetInt(1);
    const std::string kind = args->GetString(2).ToString();
    const std::string frameIdentifier = args->GetString(3).ToString();
    const bool isMain = args->GetBool(4);

    // 兩邊的 browser id 不一致代表映射不可信，丟棄以免歸因到錯的 tab。
    const int actualBrowserID = browser != nullptr ? browser->GetIdentifier() : -1;
    const bool consistent = (claimedBrowserID == actualBrowserID);

    ++g_helloMessages;
    if (!consistent) {
      ++g_helloMismatches;
    } else {
      std::lock_guard<std::mutex> lock(HandshakeMutex());
      HandshakeTable()[actualBrowserID].insert(pid);
    }

    HandshakeLog([NSString stringWithFormat:
        @"hello kind=%s pid=%d claimed=%d actual=%d main=%d frame=%zu consistent=%d",
        kind.c_str(), pid, claimedBrowserID, actualBrowserID,
        isMain ? 1 : 0, frameIdentifier.size(), consistent ? 1 : 0]);
    return true;
  }

  // --- CefRequestHandler ---

  /// 在 **IO 執行緒**呼叫：絕對不可以碰 `view_`（資料競爭）；`browser->GetIdentifier()` 可在任何執行緒讀。
  /// 回傳非 null 之後，recorder 的回呼才會被呼叫。
  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request,
      bool is_navigation,
      bool is_download,
      const CefString &request_initiator,
      bool &disable_default_handling) override {
    if (request == nullptr) {
      return nullptr;
    }
    // 不要動 disable_default_handling：設成 true 會令請求不再由 CEF 載入。
    const int browserID = browser != nullptr ? browser->GetIdentifier() : -1;
    return new ScopeResourceRecorder(browserID, (int)request->GetResourceType(),
                                     request->GetURL(),
                                     request->GetFirstPartyForCookies());
  }

  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                 TerminationStatus status,
                                 int error_code,
                                 const CefString &error_string) override {
    CEF_REQUIRE_UI_THREAD();
    // renderer 崩潰時主進程仍然正常，這裡是唯一的通知。
    const int total = ++g_rendererTerminations;
    SCOPETRACE("Renderer 非正常結束 status=%d error=%d（累計 %d）：%s",
               (int)status, error_code, total, error_string.ToString().c_str());
    [view_ cefRendererTerminatedWithStatus:(NSInteger)status
                                 errorCode:(NSInteger)error_code
                                   message:NSStringFromCef(error_string)];
  }

  // --- CefLifeSpanHandler ---

  /// 頁面要求開新視窗（`target="_blank"`、`window.open()`）。回 true ＝ 由我們處理；
  /// 回 false 時 CEF 會開一個不屬於 tab strip 的原生 popup 視窗。
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString &target_url,
                     const CefString &target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures &popup_features,
                     CefWindowInfo &window_info,
                     CefRefPtr<CefClient> &client,
                     CefBrowserSettings &settings,
                     CefRefPtr<CefDictionaryValue> &extra_info,
                     bool *no_javascript_access) override {
    CEF_REQUIRE_UI_THREAD();
    const std::string url = target_url.ToString();

    // `window.open(url, '_self')`：在同一個分頁換頁。
    if (target_disposition == CEF_WOD_CURRENT_TAB) {
      if (!url.empty()) {
        [view_ loadURLString:NSStringFromCef(target_url)];
      }
      return true;
    }

    // 沒有網址的 popup（`window.open()` 後才 `document.write`）接不到 tab strip 上，取消並留下追蹤。
    if (url.empty()) {
      SCOPETRACE("OnBeforePopup 無網址（disposition=%d popup=%d），已取消",
                 static_cast<int>(target_disposition), popup_id);
      return true;
    }

    // 只有明確要求背景（例如 ⌘ 點連結）才在背景開，其餘一律前景。
    const BOOL foreground = target_disposition != CEF_WOD_NEW_BACKGROUND_TAB;
    SCOPETRACE("OnBeforePopup %s disposition=%d foreground=%d",
               url.c_str(), static_cast<int>(target_disposition), foreground ? 1 : 0);

    const BOOL handled = [view_ cefOpenURLInNewTab:NSStringFromCef(target_url)
                                        foreground:foreground];
    if (!handled) {
      // 沒有 delegate 接手：回 false 讓 CEF 開原生 popup 視窗，內容至少看得到。
      SCOPETRACE("OnBeforePopup 沒有 delegate 接手，交回 CEF 預設處理");
    }
    return handled;
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    browser_ = browser;
    [view_ cefDidCreateBrowser];
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                 CefRefPtr<CefFrame> frame,
                 int httpStatusCode) override {
    CEF_REQUIRE_UI_THREAD();
    const bool isMain = frame && frame->IsMain();
    SCOPETRACE("OnLoadEnd main=%s status=%d", isMain ? "Y" : "N", httpStatusCode);
    if (isMain) {
      [view_ cefDidFinishLoading];
    }
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("OnBeforeClose");
    browser_ = nullptr;
    [view_ cefDidCloseBrowser];
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("DoClose → 由我們自己拆視圖（回傳 true）");
    // **一定要回傳 true。** 回 false 時 CEF 會對頂層父視窗發 `performClose:`，即關掉整個主視窗。
    // 回 true 之後必須自己拆掉 browser 的視圖，否則 `OnBeforeClose` 永遠不來。
    [view_ scheduleViewTeardown];
    return true;
  }

  // --- CefLoadHandler ---

  void OnLoadStart(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   TransitionType transition_type) override {
    CEF_REQUIRE_UI_THREAD();
    if (frame && frame->IsMain()) {
      [view_ cefDidStartLoading];
    }
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString &errorText,
                   const CefString &failedUrl) override {
    CEF_REQUIRE_UI_THREAD();
    if (frame == nullptr || !frame->IsMain()) {
      return;
    }
    if (IsBenignLoadError(errorCode)) {
      return;
    }
    NSString *message =
        [NSString stringWithFormat:@"%@（%d）%@",
                                   NSStringFromCef(errorText),
                                   static_cast<int>(errorCode),
                                   NSStringFromCef(failedUrl)];
    [view_ cefDidFailLoadWithMessage:message];
  }

  // --- CefDisplayHandler ---

  void OnTitleChange(CefRefPtr<CefBrowser> browser,
                     const CefString &title) override {
    CEF_REQUIRE_UI_THREAD();
    [view_ cefDidChangeTitle:NSStringFromCef(title)];
  }

  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString &url) override {
    CEF_REQUIRE_UI_THREAD();
    if (frame && frame->IsMain()) {
      [view_ cefDidChangeURL:NSStringFromCef(url)];
    }
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                        cef_log_severity_t level,
                        const CefString &message,
                        const CefString &source,
                        int line) override {
    CEF_REQUIRE_UI_THREAD();
    NSString *text = NSStringFromCef(message);
    // `SCOPE:` 是我們自己的回程通道（見 probeJavaScript:）；回 true 避免 CEF 再寫一次 log。
    if ([text hasPrefix:@"SCOPE:"]) {
      [view_ cefProbeResult:text];
      return true;
    }
    // warning/error 轉發給殼層；仍然回 false，CEF 的正常處理不變。
    static_assert(static_cast<NSInteger>(LOGSEVERITY_WARNING) == ScopeConsoleLevelWarning &&
                      static_cast<NSInteger>(LOGSEVERITY_ERROR) == ScopeConsoleLevelError &&
                      static_cast<NSInteger>(LOGSEVERITY_FATAL) == ScopeConsoleLevelFatal,
                  "ScopeConsoleLevel 必須與 cef_log_severity_t 一致");
    if (level >= LOGSEVERITY_WARNING && level != LOGSEVERITY_DISABLE) {
      ScopeBrowserView *view = view_;
      void (^handler)(NSInteger, NSString *, NSString *, NSInteger) = view.consoleMessageHandler;
      if (handler != nil) {
        handler(static_cast<NSInteger>(level), text, NSStringFromCef(source),
                static_cast<NSInteger>(line));
      }
    }
    return false;
  }

  // --- CefFocusHandler ---

  /// 頁面要求焦點。一定要回 false：true 代表取消這次請求。
  bool OnSetFocus(CefRefPtr<CefBrowser> browser, FocusSource source) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("OnSetFocus source=%d", static_cast<int>(source));
    [view_ cefRequestsFocus];
    return false;
  }

  void OnGotFocus(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("OnGotFocus");
  }

  /// 頁面把焦點交出去（在最後一個元素再按 Tab）。目前只記錄，不搬焦點。
  void OnTakeFocus(CefRefPtr<CefBrowser> browser, bool next) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("OnTakeFocus next=%d", next ? 1 : 0);
  }

  // --- CefContextMenuHandler ---

  /// 在 CEF 的預設選單前面插入自訂項目，不清空預設項目（編輯命令由 Chromium 負責）。
  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> model) override {
    CEF_REQUIRE_UI_THREAD();
    if (params == nullptr || model == nullptr) {
      return;
    }
    NSDictionary<NSString *, id> *context = ContextFromParams(params);
    NSArray<NSDictionary<NSString *, id> *> *items = [view_ cefContextMenuItemsForContext:context];
    if (items.count == 0) {
      return;
    }

    size_t index = 0;
    bool addedTrailingSeparator = false;
    for (NSDictionary<NSString *, id> *item in items) {
      NSNumber *command = item[@"command"];
      NSString *title = item[@"title"];
      if (![command isKindOfClass:[NSNumber class]] || ![title isKindOfClass:[NSString class]]) {
        continue;
      }
      // `atEnd`（檢查元素）接在預設選單最後。
      NSNumber *atEnd = item[@"atEnd"];
      if ([atEnd isKindOfClass:[NSNumber class]] && atEnd.boolValue) {
        if (!addedTrailingSeparator && model->GetCount() > 0) {
          model->AddSeparator();
          addedTrailingSeparator = true;
        }
        model->AddItem(command.intValue, title.UTF8String);
        continue;
      }
      if (!model->InsertItemAt(index, command.intValue, title.UTF8String)) {
        continue;
      }
      NSNumber *enabled = item[@"enabled"];
      if ([enabled isKindOfClass:[NSNumber class]] && !enabled.boolValue) {
        model->SetEnabledAt(index, false);
      }
      ++index;
    }
    if (index > 0) {
      model->InsertSeparatorAt(index);
    }
    SCOPETRACE("OnBeforeContextMenu 插入 %zu 個自訂項目（link=%d image=%d）",
               index, context[ScopeContextMenuKeyLinkURL] != nil,
               context[ScopeContextMenuKeyImageURL] != nil);
  }

  /// 低於 `MENU_ID_USER_FIRST` 的是 CEF 預設命令，回 false 讓 CEF 自己執行。
  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id,
                            EventFlags event_flags) override {
    CEF_REQUIRE_UI_THREAD();
    if (command_id < MENU_ID_USER_FIRST) {
      return false;
    }
    // CEF 保證 `params` 與 OnBeforeContextMenu 那次的值相同，所以執行的網址與選單顯示的一致。
    NSDictionary<NSString *, id> *context =
        params != nullptr ? ContextFromParams(params) : nil;
    const BOOL handled = [view_ cefPerformContextMenuCommand:command_id context:context];
    SCOPETRACE("OnContextMenuCommand id=%d handled=%d", command_id, handled ? 1 : 0);
    return handled;
  }

  // --- CefFindHandler ---

  /// 同一次搜尋會回報多次，不同搜尋的結果也可能交錯。這裡原樣轉發，由 `FindState.apply` 過濾。
  void OnFindResult(CefRefPtr<CefBrowser> browser,
                    int identifier,
                    int count,
                    const CefRect &selectionRect,
                    int activeMatchOrdinal,
                    bool finalUpdate) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("OnFindResult id=%d count=%d ordinal=%d final=%d", identifier,
               count, activeMatchOrdinal, finalUpdate ? 1 : 0);
    [view_ cefDidFindWithIdentifier:identifier
                              count:count
                        activeMatch:activeMatchOrdinal
                              final:finalUpdate];
  }

  // --- CefDownloadHandler ---

  /// 下載開始之前問路徑。一律回 true；不呼叫 `Continue` 就等於取消。
  /// 回 false 在 Alloy 模式下也會取消，但沒有任何回呼。
  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDownloadItem> download_item,
                        const CefString &suggested_name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override {
    CEF_REQUIRE_UI_THREAD();
    if (download_item == nullptr || callback == nullptr) {
      return true;
    }
    NSString *suggested = NSStringFromCef(suggested_name);
    NSString *url = NSStringFromCef(download_item->GetURL());
    NSString *destination = [view_ cefDestinationForDownload:download_item->GetId()
                                                suggestedName:suggested
                                                          url:url];
    SCOPETRACE("OnBeforeDownload id=%u name=%s → %s", download_item->GetId(),
               suggested.UTF8String,
               destination.length > 0 ? destination.UTF8String : "(拒絕)");
    if (destination.length == 0) {
      return true;  // 不呼叫 Continue == 取消（見上面的說明）
    }
    callback->Continue(CefString(destination.UTF8String), false);
    return true;
  }

  /// 可能在 `OnBeforeDownload` **之前**就到，殼層要容忍未知的 id。
  /// `callback` 是取消下載的唯一途徑，而且只在這裡出現，所以交給 view 保管。
  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    CEF_REQUIRE_UI_THREAD();
    if (download_item == nullptr) {
      return;
    }
    const bool active = download_item->IsInProgress();
    const bool complete = download_item->IsComplete();
    const bool canceled = download_item->IsCanceled();
    SCOPETRACE("OnDownloadUpdated id=%u received=%lld total=%lld speed=%lld "
               "active=%d complete=%d canceled=%d",
               download_item->GetId(),
               static_cast<long long>(download_item->GetReceivedBytes()),
               static_cast<long long>(download_item->GetTotalBytes()),
               static_cast<long long>(download_item->GetCurrentSpeed()),
               active ? 1 : 0, complete ? 1 : 0, canceled ? 1 : 0);
    [view_ cefDidUpdateDownload:download_item->GetId()
                    currentPath:NSStringFromCef(download_item->GetFullPath())
                  receivedBytes:download_item->GetReceivedBytes()
                     totalBytes:download_item->GetTotalBytes()
                          speed:download_item->GetCurrentSpeed()
                       isActive:active
                     isComplete:complete
                     isCanceled:canceled
                       callback:callback];
  }

  // --- CefJSDialogHandler ---

  /// 頁面彈出 `alert`／`confirm`／`prompt`。一定要回 true（自己畫 sheet）：
  /// CEF 的預設實作會 `runModal` 卡住主執行緒，而且不通知開關，休眠守衛就看不到 modal。
  bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                  const CefString &origin_url,
                  JSDialogType dialog_type,
                  const CefString &message_text,
                  const CefString &default_prompt_text,
                  CefRefPtr<CefJSDialogCallback> callback,
                  bool &suppress_message) override {
    CEF_REQUIRE_UI_THREAD();
    suppress_message = false;
    [view_ cefShowJSDialogOfType:(NSInteger)dialog_type
                         message:NSStringFromCef(message_text)
                     defaultText:NSStringFromCef(default_prompt_text)
                        callback:callback];
    return true;
  }

  /// `onbeforeunload` 維持 CEF 預設（回 false）。休眠走 `CloseBrowser(true)`，不會觸發它。
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString &message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    CEF_REQUIRE_UI_THREAD();
    return false;
  }

  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    // 導航會取消 pending 的對話盒。
    [view_ cefResetJSDialogState];
  }

  // 由 view 讀取。關閉之後必須清空引用，見 OnBeforeClose。
  CefRefPtr<CefBrowser> browser_;

 private:
  __weak ScopeBrowserView *view_;

  IMPLEMENT_REFCOUNTING(ScopeClient);
};

// MARK: - CDP 觀察者

/// 背景收 CDP 事件與方法結果，不開 DevTools 視窗。只持有 view 的 weak 引用。
/// 事件在這裡先過濾，避免為高頻事件（如 `Network.dataReceived`）複製 bytes。
class ScopeDevToolsObserver : public CefDevToolsMessageObserver {
 public:
  explicit ScopeDevToolsObserver(ScopeBrowserView *view) : view_(view) {}

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                              int message_id,
                              bool success,
                              const void *result,
                              size_t result_size) override {
    CEF_REQUIRE_UI_THREAD();
    NSString *json = nil;
    if (success) {
      json = result != nullptr
                 ? [[NSString alloc] initWithBytes:result length:result_size encoding:NSUTF8StringEncoding]
                 : @"{}";
    }
    [view_ cefDevToolsMethodResult:message_id resultJSON:json];
  }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                       const CefString &method,
                       const void *params,
                       size_t params_size) override {
    CEF_REQUIRE_UI_THREAD();
    static const std::set<std::string> forwarded = {
        "Runtime.exceptionThrown",   "Runtime.consoleAPICalled", "Network.requestWillBeSent",
        "Network.responseReceived",  "Network.loadingFinished",  "Network.loadingFailed",
    };
    const std::string name = method.ToString();
    if (forwarded.count(name) == 0) {
      return;
    }
    ScopeBrowserView *view = view_;
    void (^handler)(NSString *, NSData *) = view.devToolsEventHandler;
    if (handler == nil) {
      return;
    }
    NSData *data = params != nullptr ? [NSData dataWithBytes:params length:params_size] : [NSData data];
    handler([NSString stringWithUTF8String:name.c_str()] ?: @"", data);
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    // 事件訂閱隨之失效；下一次導航開始時重新 enable。
    [view_ cefDevToolsAgentDetached];
  }

 private:
  __weak ScopeBrowserView *view_;

  IMPLEMENT_REFCOUNTING(ScopeDevToolsObserver);
};

// MARK: - view 的實作

/// browser 建立之前就可以設定，`OnAfterCreated` 補做。
struct ScopeViewportEmulation {
  bool active = false;
  int width = 0;
  int height = 0;
  double scale = 0;
  bool mobile = false;
  bool touch = false;
  std::string userAgent;
};

@implementation ScopeBrowserView {
  CefRefPtr<ScopeClient> _client;
  BOOL _browserCreated;
  BOOL _creating;
  BOOL _closing;

  /// 建立時記下的 browser id。`OnBeforeClose` 回呼到這裡時 `browser_` 已是 null，那時再問只會得到 0。
  NSInteger _identifierOnCreate;
  NSString *_pendingURL;
  NSString *_pageTitle;
  NSString *_pageURL;

  /// download id → 取消用的回呼（`Cancel()` 只能經它呼叫）。只在 UI 執行緒讀寫。
  std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> _downloadCallbacks;

  /// browser 建立之前就要求了焦點，`OnAfterCreated` 之後補做。
  BOOL _pendingFocus;

  ScopeViewportEmulation _viewport;

  /// CDP 觀察者的註冊（放手 = 取消註冊）與待答的方法呼叫（message id → 回呼）。
  CefRefPtr<CefRegistration> _devToolsRegistration;
  NSMutableDictionary<NSNumber *, void (^)(NSString *)> *_devToolsCallbacks;
  /// agent 曾經 detach：事件訂閱已失效，要重新 enable。
  BOOL _devToolsNeedsEnable;
  /// CDP 的初始設定已生效（或放棄等待），可以開始導航。在那之前網址留在 `_pendingURL`。
  BOOL _devToolsReady;
  /// 第一個真正的頁面 commit 之後，要把起始的 `about:blank` 從歷史拿走。
  BOOL _dropInitialBlankEntry;

  /// 待答的 JS 查詢：token → 回呼。
  NSInteger _probeToken;
  NSMutableDictionary<NSNumber *, void (^)(NSString *)> *_probeCallbacks;

  /// 正開著的 JS 對話盒。callback 必須由我們執行一次，或由 CEF 在導航時丟棄。
  CefRefPtr<CefJSDialogCallback> _jsDialogCallback;
  NSWindow *_jsDialogSheet;
  BOOL _jsDialogOpen;
  NSInteger _jsDialogCount;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
  self = [super initWithFrame:frameRect];
  if (self) {
    // 必須與 ContentContainerView 一樣 layer-backed：混用會令 z-order 錯亂，frame 正確但不繪製。
    self.wantsLayer = YES;
    self.autoresizesSubviews = YES;
    _probeCallbacks = [NSMutableDictionary dictionary];
    _devToolsCallbacks = [NSMutableDictionary dictionary];
    _jsDialogCount = 0;
  }
  return self;
}

- (void)dealloc {
  // 補救：正常流程在 `OnBeforeClose` 之後才放手，此時不應該還有 browser。
  // `CefShutdown` 之後碰任何 CEF 物件都會 crash，所以要先看引擎是否還在跑。
  if (_client != nullptr) {
    CefRefPtr<CefBrowser> browser = _client->browser_;
    if (browser != nullptr && [ScopeEngine isRunning]) {
      browser->GetHost()->CloseBrowser(true);
    }
    _client->browser_ = nullptr;
    _client = nullptr;
  }
}

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (BOOL)isBrowserCreated {
  return _browserCreated;
}

- (NSInteger)browserIdentifier {
  CefRefPtr<CefBrowser> browser = [self browser];
  return browser != nullptr ? (NSInteger)browser->GetIdentifier() : 0;
}

- (NSString *)pageTitle {
  return _pageTitle;
}

- (NSString *)pageURL {
  return _pageURL;
}

- (BOOL)canGoBack {
  CefRefPtr<CefBrowser> browser = [self browser];
  return browser != nullptr && browser->CanGoBack();
}

- (BOOL)canGoForward {
  CefRefPtr<CefBrowser> browser = [self browser];
  return browser != nullptr && browser->CanGoForward();
}

- (BOOL)hasVisibleNavigationEntry {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return NO;
  }
  return browser->GetHost()->GetVisibleNavigationEntry() != nullptr;
}

- (BOOL)hasPostDataNavigation {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return NO;
  }
  // 只可在 UI 執行緒呼叫。about:blank、剛導航、剛建立時可能是 null。
  CefRefPtr<CefNavigationEntry> entry = browser->GetHost()->GetVisibleNavigationEntry();
  if (entry == nullptr) {
    return NO;
  }
  return entry->HasPostData() ? YES : NO;
}

- (CefRefPtr<CefBrowser>)browser {
  if (_client == nullptr) {
    return nullptr;
  }
  return _client->browser_;
}

// MARK: - 建立

- (void)createBrowserIfNeeded {
  // CreateBrowser 是非同步的：沒有 `_creating`，`OnAfterCreated` 之前的重複呼叫會建立兩個 browser。
  if (_browserCreated || _creating || _closing) {
    return;
  }
  if (![ScopeEngine isRunning]) {
    return;
  }
  // 必須等 view 進了 window：否則 `CreateBrowser` 不報錯，但 `OnAfterCreated` 永遠不來。
  // 由 `viewDidMoveToWindow` 再次觸發。
  if (self.window == nil) {
    SCOPETRACE("createBrowserIfNeeded: 尚未進入 window，延後");
    return;
  }

  _client = new ScopeClient(self);

  CefWindowInfo windowInfo;
  const int width = MAX(1, (int)NSWidth(self.bounds));
  const int height = MAX(1, (int)NSHeight(self.bounds));
  // 第三個參數是 NSView*：CEF 會把自己的原生 view 掛成它的子視圖。
  windowInfo.SetAsChild((__bridge void *)self, CefRect(0, 0, width, height));

  CefBrowserSettings settings;
  // 避免第一幀之前閃黑。
  settings.background_color = 0xFFFFFFFF;

  // 一律先開空白頁，排隊的網址留在 `_pendingURL`，由 `markDevToolsReady` 送出：
  // CDP 要等 `OnAfterCreated` 才能設定，直接開目標網址會漏掉最早的請求，也來不及換 UA。
  const std::string initialURL = "about:blank";

  SCOPETRACE("CreateBrowser url=%s bounds=%dx%d window=%s",
             initialURL.c_str(), width, height,
             self.window != nil ? "Y" : "N");
  _creating = YES;
  const bool created = CefBrowserHost::CreateBrowser(
      windowInfo, _client, CefString(initialURL), settings, nullptr, nullptr);
  SCOPETRACE("CreateBrowser 回傳 %s", created ? "true" : "false");
}

/// 拆掉 CEF 的子視圖。不可以在 `DoClose` 裡直接拆（CEF 仍在使用），要排到下一輪 run loop。
/// 必須用 `CFRunLoopPerformBlock` 而不是 `dispatch_async`：`CefRunMessageLoop` 之下主 dispatch queue
/// 不保證抽水，block 可能永遠不執行，`OnBeforeClose` 就不會來。
- (void)scheduleViewTeardown {
  CFRunLoopRef runLoop = CFRunLoopGetMain();
  CFRunLoopPerformBlock(runLoop, kCFRunLoopCommonModes, ^{
    SCOPETRACE("拆掉 CEF 的子視圖（%lu 個）", (unsigned long)self.subviews.count);
    for (NSView *child in [self.subviews copy]) {
      [child removeFromSuperview];
    }
  });
  CFRunLoopWakeUp(runLoop);
}

- (void)cefDidCreateBrowser {
  SCOPETRACE("OnAfterCreated 進來了");
  ScopeBrowserView *keepAlive = self;
  _creating = NO;
  _browserCreated = YES;
  _identifierOnCreate = [self browserIdentifier];

  if (_closing) {
    // 建立途中已被要求關閉：直接關掉，由 `OnBeforeClose` 釋放 client。
    SCOPETRACE("OnAfterCreated 時已在關閉，直接關掉");
    CefRefPtr<CefBrowser> browser = [self browser];
    if (browser != nullptr) {
      browser->GetHost()->CloseBrowser(true);
    }
    return;
  }

  [self adoptCefSubviews];
  [self notifyWasResized];

  // 要在任何導航之前，才收得到第一個請求與第一個錯誤。
  int lastSetupID = [self startDevToolsObserver];

  // 要在任何導航之前：第一個請求就應該帶手機 UA。
  if (_viewport.active) {
    const int viewportID = [self applyViewportEmulation];
    // 觀察者註冊失敗（0）就收不到任何回覆，不要等。
    lastSetupID = lastSetupID != 0 ? viewportID : 0;
  }

  [self waitForDevToolsSetup:lastSetupID];

  if (_pendingFocus) {
    [self focusContent];
  }

  [self.delegate scopeBrowserDidCreate:keepAlive];
}

/// `WasResized()` 不一定會同步更新子視圖的 frame，所以明確設定 autoresizingMask。
- (void)adoptCefSubviews {
  for (NSView *child in self.subviews) {
    child.frame = self.bounds;
    child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  }
}

- (void)notifyWasResized {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return;
  }
  browser->GetHost()->WasResized();
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];
  [self notifyWasResized];
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  // browser 真正的建立時機。引擎晚於視窗就緒時，由 `engineDidStart` 再叫一次。
  if (self.window != nil) {
    [self createBrowserIfNeeded];
  }
  [self notifyWasResized];
}

// MARK: - 導航

- (void)loadURLString:(NSString *)urlString {
  if (urlString.length == 0 || _closing) {
    return;
  }
  [self createBrowserIfNeeded];

  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefFrame> frame = browser != nullptr ? browser->GetMainFrame() : nullptr;
  if (frame == nullptr || !_devToolsReady) {
    // 未就緒：排隊，`markDevToolsReady` 會送出。
    _pendingURL = [urlString copy];
    return;
  }
  frame->LoadURL(CefString(urlString.UTF8String));
}

- (void)reload {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser != nullptr) {
    browser->Reload();
  }
}

- (void)reloadIgnoringCache {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser != nullptr) {
    browser->ReloadIgnoreCache();
  }
}

- (void)showDevTools {
  [self showDevToolsInspectingPoint:NSMakePoint(-1, -1)];
}

- (void)showDevToolsInspectingPoint:(NSPoint)point {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return;
  }
  // 沒有 parent 的 `CefWindowInfo` 會開獨立的原生視窗；已開著時 CEF 只會帶到前面。
  // client 給 nullptr：DevTools 不經 ScopeClient，不進 tab strip、也不記帳。
  CefWindowInfo windowInfo;
  CefString(&windowInfo.window_name) = "Scope DevTools";
  CefBrowserSettings settings;
  const CefPoint inspect = (point.x >= 0 && point.y >= 0)
      ? CefPoint((int)point.x, (int)point.y) : CefPoint();
  SCOPETRACE("ShowDevTools inspect=%d,%d", inspect.x, inspect.y);
  browser->GetHost()->ShowDevTools(windowInfo, nullptr, settings, inspect);
}

// MARK: - 視口模擬

- (void)setViewportEmulationWidth:(NSInteger)width
                           height:(NSInteger)height
                deviceScaleFactor:(double)scale
                           mobile:(BOOL)mobile
                        userAgent:(NSString *)userAgent
                            touch:(BOOL)touch {
  _viewport.active = true;
  _viewport.width = (int)width;
  _viewport.height = (int)height;
  _viewport.scale = scale;
  _viewport.mobile = mobile;
  _viewport.touch = touch;
  _viewport.userAgent = userAgent.UTF8String ?: "";
  [self applyViewportEmulation];
}

- (void)clearViewportEmulation {
  if (!_viewport.active) {
    // 從來沒有模擬過：不要為了清空而開一個 CDP session。
    return;
  }
  _viewport = ScopeViewportEmulation();
  [self applyViewportEmulation];
}

/// browser 未建立就不做，`cefDidCreateBrowser` 會補。回傳最後一個方法的 message id（0 ＝ 沒有送出）。
- (int)applyViewportEmulation {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr || _closing) {
    return 0;
  }
  SCOPETRACE("視口模擬 active=%d %dx%d", _viewport.active ? 1 : 0, _viewport.width, _viewport.height);

  CefRefPtr<CefDictionaryValue> metrics = CefDictionaryValue::Create();
  if (_viewport.active) {
    metrics->SetInt("width", _viewport.width);
    metrics->SetInt("height", _viewport.height);
    metrics->SetDouble("deviceScaleFactor", _viewport.scale);
    metrics->SetBool("mobile", _viewport.mobile);
    metrics->SetInt("screenWidth", _viewport.width);
    metrics->SetInt("screenHeight", _viewport.height);
    host->ExecuteDevToolsMethod(0, "Emulation.setDeviceMetricsOverride", metrics);
  } else {
    host->ExecuteDevToolsMethod(0, "Emulation.clearDeviceMetricsOverride", metrics);
  }

  // 空字串 = 取消覆寫。
  CefRefPtr<CefDictionaryValue> agent = CefDictionaryValue::Create();
  agent->SetString("userAgent", _viewport.userAgent);
  host->ExecuteDevToolsMethod(0, "Emulation.setUserAgentOverride", agent);

  CefRefPtr<CefDictionaryValue> touch = CefDictionaryValue::Create();
  touch->SetBool("enabled", _viewport.touch);
  if (_viewport.touch) {
    touch->SetInt("maxTouchPoints", 5);
  }
  const int messageID =
      host->ExecuteDevToolsMethod(0, "Emulation.setTouchEmulationEnabled", touch);

  host->WasResized();
  return messageID;
}

- (void)stopLoading {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser != nullptr) {
    browser->StopLoad();
  }
}

- (void)goBack {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser != nullptr && browser->CanGoBack()) {
    browser->GoBack();
  }
}

- (void)goForward {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser != nullptr && browser->CanGoForward()) {
    browser->GoForward();
  }
}

- (NSView *)cefContentView {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return nil;
  }
  // macOS 的 `CefWindowHandle` 就是 NSView*。
  return (__bridge NSView *)browser->GetHost()->GetWindowHandle();
}

- (void)focusContent {
  CefRefPtr<CefBrowser> browser = [self browser];
  NSView *target = [self cefContentView];

  if (browser == nullptr || target == nil) {
    // 開新分頁時，焦點要求往往比 `OnAfterCreated` 更早到；由 `cefDidCreateBrowser` 補做。
    _pendingFocus = YES;
    SCOPETRACE("focusContent: browser 未就緒，延後");
    return;
  }

  [self cefRequestsFocus];
  browser->GetHost()->SetFocus(true);
}

/// 只設 first responder，不呼叫 `SetFocus`：`OnSetFocus` 由 CEF 發起，renderer 已經認為自己有焦點。
- (void)cefRequestsFocus {
  NSView *target = [self cefContentView];
  if (target == nil || target.window == nil) {
    _pendingFocus = YES;
    return;
  }
  _pendingFocus = NO;

  NSWindow *window = self.window;
  if (window == nil) {
    _pendingFocus = YES;
    return;
  }
  if (window.firstResponder != target) {
    // SCOPETRACE 是 fprintf，不支援 %@。
    SCOPETRACE("焦點：%s → %s",
               NSStringFromClass([window.firstResponder class]).UTF8String,
               NSStringFromClass([target class]).UTF8String);
    [window makeFirstResponder:target];
  }
}

// MARK: - 頁內搜尋

- (void)findText:(NSString *)text
         forward:(BOOL)forward
       matchCase:(BOOL)matchCase
        findNext:(BOOL)findNext {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    // 不排隊：搜尋延後執行會令頁面突然自己捲動。
    SCOPETRACE("findText: browser 未就緒，忽略");
    return;
  }
  const std::string query = text.length > 0 ? std::string(text.UTF8String) : std::string();
  SCOPETRACE("findText \"%s\" forward=%d findNext=%d", query.c_str(), forward ? 1 : 0,
             findNext ? 1 : 0);
  // 空字串會停止搜尋但不清高亮；清除要用 `stopFindingWithSelectionCleared:`。
  browser->GetHost()->Find(query, forward ? true : false, matchCase ? true : false,
                           findNext ? true : false);
}

- (void)stopFindingWithSelectionCleared:(BOOL)clearSelection {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return;
  }
  SCOPETRACE("stopFinding clearSelection=%d", clearSelection ? 1 : 0);
  browser->GetHost()->StopFinding(clearSelection ? true : false);
}

// MARK: - CDP

/// 回傳 `Network.enable` 的 message id（0 ＝ 註冊或送出失敗）。
- (int)startDevToolsObserver {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr || _devToolsRegistration != nullptr) {
    return 0;
  }
  _devToolsRegistration = host->AddDevToolsMessageObserver(new ScopeDevToolsObserver(self));
  return [self enableDevToolsDomains];
}

/// `ExecuteDevToolsMethod` 是非同步的：等 `messageID` 的回覆才放行導航，否則 `LoadURL` 會跑在 `Network.enable` 前面。
/// 送不出（0）、agent detach、逾時都照樣放行。
- (void)waitForDevToolsSetup:(int)messageID {
  if (messageID == 0) {
    [self markDevToolsReady];
    return;
  }
  __weak ScopeBrowserView *weakSelf = self;
  _devToolsCallbacks[@(messageID)] = ^(NSString *) {
    // 下一輪 run loop 才導航：在 CDP 訊息派發途中 `LoadURL` 會重入 Chromium 的 observer list（Check failed）。
    CFRunLoopRef runLoop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(runLoop, kCFRunLoopCommonModes, ^{
      [weakSelf markDevToolsReady];
    });
    CFRunLoopWakeUp(runLoop);
  };
  // 用 timer 而不是 `dispatch_after`：主 dispatch queue 不保證抽水（見 `scheduleViewTeardown`）。
  NSTimer *timer = [NSTimer timerWithTimeInterval:0.25
                                          repeats:NO
                                            block:^(NSTimer *) {
                                              [weakSelf cefDevToolsMethodResult:messageID
                                                                     resultJSON:nil];
                                            }];
  [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

/// 放行導航：送出排隊中的網址。只有第一次有作用。
- (void)markDevToolsReady {
  if (_devToolsReady) {
    return;
  }
  _devToolsReady = YES;
  if (_closing || _pendingURL.length == 0) {
    return;
  }
  NSString *url = _pendingURL;
  _pendingURL = nil;
  _dropInitialBlankEntry = YES;
  [self loadURLString:url];
}

/// 移除起始的 `about:blank`，否則新開與還原的分頁會有一個通往空白頁的「上一頁」。
- (void)dropInitialBlankEntryIfNeeded {
  if (!_dropInitialBlankEntry) {
    return;
  }
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefFrame> frame = browser != nullptr ? browser->GetMainFrame() : nullptr;
  // 空白頁自己的 `OnLoadStart` 可能比 CDP 的回覆晚到，那一次不算。
  if (frame == nullptr || frame->GetURL() == "about:blank") {
    return;
  }
  _dropInitialBlankEntry = NO;
  browser->GetHost()->ExecuteDevToolsMethod(0, "Page.resetNavigationHistory", nullptr);
}

/// `Network.enable` 帶固定緩衝上限以限制記憶體；超出上限的 body 無法取回。
/// 回傳 `Network.enable` 的 message id（0 ＝ 沒有送出）。
- (int)enableDevToolsDomains {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr || _devToolsRegistration == nullptr) {
    return 0;
  }
  _devToolsNeedsEnable = NO;
  host->ExecuteDevToolsMethod(0, "Runtime.enable", nullptr);
  CefRefPtr<CefDictionaryValue> network = CefDictionaryValue::Create();
  network->SetInt("maxTotalBufferSize", 2097152);
  network->SetInt("maxResourceBufferSize", 262144);
  return host->ExecuteDevToolsMethod(0, "Network.enable", network);
}

- (void)cefDevToolsAgentDetached {
  _devToolsNeedsEnable = YES;
  [self failPendingDevToolsCallbacks];
}

- (void)executeDevToolsMethod:(NSString *)method
                   paramsJSON:(NSString *)paramsJSON
                      timeout:(NSTimeInterval)timeout
                   completion:(void (^)(NSString *))completion {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr || _closing || _devToolsRegistration == nullptr) {
    completion(nil);
    return;
  }
  CefRefPtr<CefDictionaryValue> params;
  if (paramsJSON.length > 0) {
    CefRefPtr<CefValue> value = CefParseJSON(CefString(paramsJSON.UTF8String ?: ""), JSON_PARSER_RFC);
    if (value == nullptr || value->GetType() != VTYPE_DICTIONARY) {
      completion(nil);
      return;
    }
    params = value->GetDictionary();
  }
  const int messageID = host->ExecuteDevToolsMethod(0, CefString(method.UTF8String ?: ""), params);
  if (messageID == 0) {
    completion(nil);
    return;
  }
  NSNumber *key = @(messageID);
  _devToolsCallbacks[key] = [completion copy];

  // agent detach 時結果不會送達，用逾時保證有回覆。
  __weak ScopeBrowserView *weakSelf = self;
  const NSTimeInterval wait = MAX(0.05, timeout);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [weakSelf cefDevToolsMethodResult:messageID resultJSON:nil];
                 });
}

/// 結果、逾時、關閉三者誰先到誰算，回呼只會被叫一次。
- (void)cefDevToolsMethodResult:(int)messageID resultJSON:(NSString *)json {
  NSNumber *key = @(messageID);
  void (^callback)(NSString *) = _devToolsCallbacks[key];
  if (callback == nil) {
    return;
  }
  [_devToolsCallbacks removeObjectForKey:key];
  callback(json);
}

- (void)failPendingDevToolsCallbacks {
  if (_devToolsCallbacks.count == 0) {
    return;
  }
  NSArray<void (^)(NSString *)> *pending = _devToolsCallbacks.allValues;
  [_devToolsCallbacks removeAllObjects];
  for (void (^callback)(NSString *) in pending) {
    callback(nil);
  }
}

// MARK: - Agent 原生輸入

- (BOOL)sendMouseClickAtX:(NSInteger)x y:(NSInteger)y clickCount:(NSInteger)clickCount {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr) {
    return NO;
  }
  CefMouseEvent ev;
  ev.x = (int)x;
  ev.y = (int)y;
  ev.modifiers = 0;
  host->SendMouseMoveEvent(ev, false);
  host->SendMouseClickEvent(ev, MBT_LEFT, false, (int)clickCount);
  host->SendMouseClickEvent(ev, MBT_LEFT, true, (int)clickCount);
  return YES;
}

- (BOOL)sendMouseWheelAtX:(NSInteger)x y:(NSInteger)y deltaX:(NSInteger)deltaX deltaY:(NSInteger)deltaY {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr) {
    return NO;
  }
  // 用 CDP 而不是 `SendMouseWheelEvent`：後者在第二個視窗（`--new-window`）會 crash。
  // 本方法正數 = 向上捲；CDP 跟 DOM `WheelEvent`，正數 = 向下捲，所以要反號。
  CefRefPtr<CefDictionaryValue> wheel = CefDictionaryValue::Create();
  wheel->SetString("type", "mouseWheel");
  wheel->SetInt("x", (int)x);
  wheel->SetInt("y", (int)y);
  wheel->SetInt("deltaX", (int)-deltaX);
  wheel->SetInt("deltaY", (int)-deltaY);
  return host->ExecuteDevToolsMethod(0, "Input.dispatchMouseEvent", wheel) != 0;
}

- (BOOL)sendKeyPressWithWindowsKeyCode:(NSInteger)windowsKeyCode
                         nativeKeyCode:(NSInteger)nativeKeyCode
                             character:(uint16_t)character
                             modifiers:(uint32_t)modifiers {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr) {
    return NO;
  }
  // 用 CDP 而不是 `SendKeyEvent`：在背景分頁與未聚焦視窗一樣生效，不搶視窗焦點。
  CefRefPtr<CefDictionaryValue> down = CefDictionaryValue::Create();
  down->SetString("type", character != 0 ? "keyDown" : "rawKeyDown");
  down->SetInt("windowsVirtualKeyCode", (int)windowsKeyCode);
  down->SetInt("nativeVirtualKeyCode", (int)nativeKeyCode);
  if (modifiers != 0) {
    down->SetInt("modifiers", (int)modifiers);
  }
  if (character != 0) {
    NSString *ch = [NSString stringWithCharacters:&character length:1];
    down->SetString("text", ch.UTF8String);
    down->SetString("unmodifiedText", ch.UTF8String);
  }
  if (windowsKeyCode == 8) {
    down->SetString("key", "Backspace");
    down->SetString("code", "Backspace");
    CefRefPtr<CefListValue> cmds = CefListValue::Create();
    cmds->SetString(0, "deleteBackward");
    down->SetList("commands", cmds);
  } else if (windowsKeyCode == 46) {
    down->SetString("key", "Delete");
    down->SetString("code", "Delete");
    CefRefPtr<CefListValue> cmds = CefListValue::Create();
    cmds->SetString(0, "deleteForward");
    down->SetList("commands", cmds);
  }
  const int downID = host->ExecuteDevToolsMethod(0, "Input.dispatchKeyEvent", down);

  CefRefPtr<CefDictionaryValue> up = CefDictionaryValue::Create();
  up->SetString("type", "keyUp");
  up->SetInt("windowsVirtualKeyCode", (int)windowsKeyCode);
  up->SetInt("nativeVirtualKeyCode", (int)nativeKeyCode);
  if (modifiers != 0) {
    up->SetInt("modifiers", (int)modifiers);
  }
  const int upID = host->ExecuteDevToolsMethod(0, "Input.dispatchKeyEvent", up);
  return downID != 0 && upID != 0;
}

- (BOOL)sendTextInput:(NSString *)text {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefBrowserHost> host = browser != nullptr ? browser->GetHost() : nullptr;
  if (host == nullptr) {
    return NO;
  }
  // 整段 Unicode 原子提交，在背景分頁與未聚焦視窗也會觸發 beforeinput／input。
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("text", text.UTF8String ?: "");
  return host->ExecuteDevToolsMethod(0, "Input.insertText", params) != 0;
}

- (void)cefDidFindWithIdentifier:(NSInteger)identifier
                           count:(NSInteger)count
                     activeMatch:(NSInteger)activeMatchOrdinal
                           final:(BOOL)finalUpdate {
  [self.delegate scopeBrowser:self
      didFindWithIdentifier:identifier
                      count:count
                activeMatch:activeMatchOrdinal
                      final:finalUpdate];
}

// MARK: - 下載

- (NSString *)cefDestinationForDownload:(uint32_t)downloadID
                          suggestedName:(NSString *)suggestedName
                                    url:(NSString *)url {
  // `Content-Disposition: attachment` 沒有 filename 時，suggested_name 是空字串。
  NSString *name = suggestedName.length > 0 ? suggestedName : @"download";
  return [self.delegate scopeBrowser:self
       destinationForDownloadWithID:downloadID
                       suggestedName:name
                                 url:(url.length > 0 ? url : @"")];
}

- (void)cefDidUpdateDownload:(uint32_t)downloadID
                 currentPath:(NSString *)currentPath
               receivedBytes:(int64_t)receivedBytes
                  totalBytes:(int64_t)totalBytes
                       speed:(int64_t)speed
                    isActive:(BOOL)isActive
                  isComplete:(BOOL)isComplete
                  isCanceled:(BOOL)isCanceled
                    callback:(CefRefPtr<CefDownloadItemCallback>)callback {
  // 只在下載進行中保留回呼，避免鎖住 CEF 的物件。
  if (callback != nullptr) {
    if (isActive && !isComplete && !isCanceled) {
      _downloadCallbacks[downloadID] = callback;
    } else {
      _downloadCallbacks.erase(downloadID);
    }
  }
  [self.delegate scopeBrowser:self
      didUpdateDownloadWithID:downloadID
                  currentPath:(currentPath.length > 0 ? currentPath : @"")
                receivedBytes:receivedBytes
                   totalBytes:totalBytes
                        speed:speed
                     isActive:isActive
                   isComplete:isComplete
                   isCanceled:isCanceled];
}

- (void)cancelDownloadWithID:(uint32_t)downloadID {
  auto it = _downloadCallbacks.find(downloadID);
  if (it == _downloadCallbacks.end()) {
    // 已完成或從未收到更新，不是錯誤。
    SCOPETRACE("cancelDownload id=%u 沒有回呼（已完成？）", downloadID);
    return;
  }
  // 先搬出來再 erase：map 可能持有最後一個引用。
  CefRefPtr<CefDownloadItemCallback> callback = it->second;
  _downloadCallbacks.erase(it);
  if (callback != nullptr) {
    SCOPETRACE("cancelDownload id=%u", downloadID);
    callback->Cancel();
  }
}

// MARK: - 關閉

- (BOOL)didClose {
  // `_browserCreated` 在建立之前也是 NO，要一併看 `_closing`。
  return _closing && !_browserCreated;
}

- (void)setBrowserHidden:(BOOL)hidden {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    return;
  }
  SCOPETRACE("WasHidden(%d)", hidden);
  browser->GetHost()->WasHidden(hidden ? true : false);
}

- (void)closeBrowser {
  SCOPETRACE("closeBrowser 進入（closing=%d created=%d）", _closing, _browserCreated);
  if (_closing) {
    return;
  }
  _closing = YES;

  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    if (_creating) {
      // `CreateBrowser` 已送出但 `OnAfterCreated` 未到：**不可以現在拆 client**（CEF 之後會回呼它，use-after-free）。
      // 由 `cefDidCreateBrowser` 看到 `_closing` 再關。
      SCOPETRACE("closeBrowser: 建立中，延後到 OnAfterCreated");
      return;
    }
    // 從未建立，不用等 OnBeforeClose。
    [self cefDidCloseBrowser];
    return;
  }
  browser->GetHost()->CloseBrowser(true);
}

- (void)cefDidCloseBrowser {
  SCOPETRACE("cefDidCloseBrowser");
  // 一併收掉開著的對話盒，否則按下去會對已釋放的 browser 執行 callback。
  [self cefResetJSDialogState];
  // delegate 回呼可能放掉最後一個引用，方法期間要保住 self。
  ScopeBrowserView *keepAlive = self;
  _creating = NO;
  _browserCreated = NO;

  // 要用建立時記下的 id：此時 `browser_` 已經是 null（見 `_identifierOnCreate`）。
  if (_identifierOnCreate != 0) {
    ScopeHandshakeForgetBrowser((int)_identifierOnCreate);
    _identifierOnCreate = 0;
  }

  // 還在等結果的 CDP 呼叫一律回 nil。
  _devToolsRegistration = nullptr;
  [self failPendingDevToolsCallbacks];
  _devToolsReady = NO;
  _dropInitialBlankEntry = NO;

  if (_client != nullptr) {
    _client->browser_ = nullptr;
  }
  _client = nullptr;
  _pendingURL = nil;
  // 只放掉回呼，**不取消下載**：Chromium 的下載不屬於任何一個 browser，關分頁不應該中斷它。
  _downloadCallbacks.clear();
  [self.delegate scopeBrowserDidClose:keepAlive];
}

// MARK: - 事件轉發

- (void)cefDidStartLoading {
  if (_devToolsNeedsEnable) {
    [self enableDevToolsDomains];
  }
  [self dropInitialBlankEntryIfNeeded];
  [self.delegate scopeBrowserDidStartLoading:self];
}

- (void)cefDidFinishLoading {
  [self.delegate scopeBrowserDidFinishLoading:self];
}

- (void)cefDidChangeTitle:(NSString *)title {
  _pageTitle = [title copy];
  [self.delegate scopeBrowser:self didChangeTitle:title];
}

- (void)cefDidChangeURL:(NSString *)url {
  _pageURL = [url copy];
  [self.delegate scopeBrowser:self didChangeURL:url];
}

- (void)cefDidFailLoadWithMessage:(NSString *)message {
  [self.delegate scopeBrowser:self didFailLoadWithMessage:message];
}

- (void)cefRendererTerminatedWithStatus:(NSInteger)status
                              errorCode:(NSInteger)errorCode
                                message:(NSString *)message {
  [self.delegate scopeBrowser:self
      didTerminateRendererWithStatus:status
                           errorCode:errorCode
                             message:(message.length > 0 ? message : @"(無訊息)")];
}

- (NSArray<NSDictionary<NSString *, id> *> *)cefContextMenuItemsForContext:
    (NSDictionary<NSString *, id> *)context {
  if (self.delegate == nil) {
    return @[];
  }
  NSArray<NSDictionary<NSString *, id> *> *items =
      [self.delegate scopeBrowser:self contextMenuItemsForContext:(context ?: @{})];
  return items ?: @[];
}

- (BOOL)cefPerformContextMenuCommand:(NSInteger)command
                             context:(NSDictionary<NSString *, id> *)context {
  if (self.delegate == nil) {
    return NO;
  }
  return [self.delegate scopeBrowser:self
         performContextMenuCommand:command
                            context:(context ?: @{})];
}

- (BOOL)cefOpenURLInNewTab:(NSString *)url foreground:(BOOL)foreground {
  if (self.delegate == nil) {
    return NO;
  }
  return [self.delegate scopeBrowser:self openURLInNewTab:url foreground:foreground];
}

// MARK: - JS 對話盒

- (BOOL)hasOpenJSDialog {
  return _jsDialogOpen;
}

- (NSInteger)jsDialogCount {
  return _jsDialogCount;
}

- (void)cefShowJSDialogOfType:(NSInteger)type
                      message:(NSString *)message
                  defaultText:(NSString *)defaultText
                     callback:(CefRefPtr<CefJSDialogCallback>)callback {
  if (callback == nullptr) {
    return;
  }
  ++_jsDialogCount;

  // 已經有一個開著：直接回取消，不疊第二個 sheet（`dismissOpenJSDialog` 只收得走一個）。
  if (_jsDialogOpen) {
    SCOPETRACE("JS 對話盒：已經有一個開著，直接回取消");
    callback->Continue(false, CefString(""));
    return;
  }

  NSWindow *window = self.window;
  if (window == nil) {
    // 沒有視窗可掛 sheet 時仍然要回應，否則頁面的 JS 會永遠停在 alert()。
    SCOPETRACE("JS 對話盒：沒有視窗可以掛 sheet，直接回取消");
    callback->Continue(false, CefString(""));
    return;
  }

  _jsDialogCallback = callback;
  _jsDialogOpen = YES;

  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleInformational;
  alert.messageText = message.length > 0 ? message : @"這個頁面顯示了一個對話盒";

  NSTextField *input = nil;
  switch (type) {
    case JSDIALOGTYPE_CONFIRM:
      alert.informativeText = @"頁面正在等你按「確定」或「取消」。";
      [alert addButtonWithTitle:@"確定"];
      [alert addButtonWithTitle:@"取消"];
      break;
    case JSDIALOGTYPE_PROMPT:
      alert.informativeText = @"頁面正在等你輸入。";
      [alert addButtonWithTitle:@"確定"];
      [alert addButtonWithTitle:@"取消"];
      input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
      input.stringValue = defaultText ?: @"";
      alert.accessoryView = input;
      break;
    default:
      alert.informativeText = @"頁面正在等你按「好」。";
      [alert addButtonWithTitle:@"好"];
      break;
  }

  __weak ScopeBrowserView *weakSelf = self;
  [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
    ScopeBrowserView *strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    [strongSelf cefFinishJSDialogWithSuccess:(response == NSAlertFirstButtonReturn)
                                       input:input.stringValue ?: @""];
  }];
  _jsDialogSheet = alert.window;
  SCOPETRACE("JS 對話盒：開啟 type=%ld 訊息長度=%lu", (long)type,
             (unsigned long)message.length);
}

/// 對話盒開啟之後，唯一會執行 `_jsDialogCallback` 的地方：`Continue` 呼叫兩次是 undefined behaviour。
/// `dismissOpenJSDialog` 走 `endSheet`，同樣會經 completion handler 到這裡。
- (void)cefFinishJSDialogWithSuccess:(BOOL)success input:(NSString *)input {
  if (!_jsDialogOpen) {
    return;
  }
  _jsDialogOpen = NO;
  _jsDialogSheet = nil;
  CefRefPtr<CefJSDialogCallback> callback = _jsDialogCallback;
  _jsDialogCallback = nullptr;
  if (callback == nullptr) {
    return;
  }
  const std::string text = (input ?: @"").UTF8String ?: "";
  SCOPETRACE("JS 對話盒：關閉 success=%d 輸入長度=%zu", success ? 1 : 0, text.size());
  callback->Continue(success ? true : false, CefString(text));
}

- (void)cefResetJSDialogState {
  if (!_jsDialogOpen) {
    return;
  }
  // callback 由 CEF 丟棄，不可執行。先清狀態，completion handler 之後進來就會直接返回。
  SCOPETRACE("JS 對話盒：導航取消了它");
  _jsDialogCallback = nullptr;
  _jsDialogOpen = NO;
  NSWindow *sheet = _jsDialogSheet;
  _jsDialogSheet = nil;
  if (sheet != nil) {
    [sheet.sheetParent endSheet:sheet returnCode:NSModalResponseCancel];
  }
}

- (void)dismissOpenJSDialog {
  NSWindow *sheet = _jsDialogSheet;
  if (sheet == nil || sheet.sheetParent == nil) {
    return;
  }
  [sheet.sheetParent endSheet:sheet returnCode:NSModalResponseOK];
}

// MARK: - 診斷

- (void)probeJavaScript:(NSString *)expression
             completion:(void (^)(NSString *))completion {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefFrame> frame = browser != nullptr ? browser->GetMainFrame() : nullptr;
  if (frame == nullptr) {
    completion(@"(頁面未就緒)");
    return;
  }

  const NSInteger token = ++_probeToken;
  _probeCallbacks[@(token)] = [completion copy];

  // 用 `String(expr)` 令 `undefined`／物件也變成可讀字串。
  NSString *script = [NSString stringWithFormat:
      @"(function(){try{console.log('SCOPE:%ld:'+String(%@));}"
       "catch(e){console.log('SCOPE:%ld:__ERR__'+e.message);}})()",
      (long)token, expression, (long)token];
  frame->ExecuteJavaScript(CefString(script.UTF8String), CefString(""), 0);

  // 頁面可能永遠不回覆，用逾時保證有回覆。
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   void (^pending)(NSString *) = self->_probeCallbacks[@(token)];
                   if (pending == nil) {
                     return;
                   }
                   [self->_probeCallbacks removeObjectForKey:@(token)];
                   pending(@"(逾時)");
                 });
}

- (void)cefProbeResult:(NSString *)message {
  // 格式：SCOPE:<token>:<payload>。payload 本身可以含冒號，所以只切前兩段。
  NSRange firstColon = [message rangeOfString:@":"];
  if (firstColon.location == NSNotFound) {
    return;
  }
  NSString *rest = [message substringFromIndex:firstColon.location + 1];
  // `SCOPE:PIN:<json>` 要在 integerValue 之前認：`@"PIN".integerValue == 0`，會撞上 token 0。
  if ([rest hasPrefix:@"PIN:"]) {
    if (self.pinEventHandler != nil) {
      self.pinEventHandler([rest substringFromIndex:4]);
    }
    return;
  }
  NSRange secondColon = [rest rangeOfString:@":"];
  if (secondColon.location == NSNotFound) {
    return;
  }
  const NSInteger token = [[rest substringToIndex:secondColon.location] integerValue];
  NSString *payload = [rest substringFromIndex:secondColon.location + 1];

  // token 0 保留給頁面 scroll 監聽器的主動回報；`probeJavaScript` 的 token 由 1 起，用完即棄。
  if (token == 0) {
    if (self.scrollReportHandler != nil) {
      self.scrollReportHandler(payload);
    }
    return;
  }

  void (^callback)(NSString *) = _probeCallbacks[@(token)];
  if (callback == nil) {
    return;
  }
  [_probeCallbacks removeObjectForKey:@(token)];
  callback(payload);
}

- (void)fetchTextWithCompletion:(void (^)(NSString *))completion {
  CefRefPtr<CefBrowser> browser = [self browser];
  CefRefPtr<CefFrame> frame = browser != nullptr ? browser->GetMainFrame() : nullptr;
  if (frame == nullptr) {
    completion(@"");
    return;
  }

  class TextVisitor : public CefStringVisitor {
   public:
    explicit TextVisitor(void (^callback)(NSString *)) : callback_([callback copy]) {}
    void Visit(const CefString &text) override {
      if (callback_ != nil) {
        callback_(NSStringFromCef(text));
      }
    }

   private:
    void (^callback_)(NSString *);
    IMPLEMENT_REFCOUNTING(TextVisitor);
  };

  frame->GetText(new TextVisitor(completion));
}

- (void)writePDFToPath:(NSString *)path
            completion:(void (^)(BOOL, NSString *_Nullable))completion {
  CefRefPtr<CefBrowser> browser = [self browser];
  if (browser == nullptr) {
    completion(NO, @"瀏覽器未建立");
    return;
  }

  class PdfCallback : public CefPdfPrintCallback {
   public:
    explicit PdfCallback(void (^callback)(BOOL, NSString *))
        : callback_([callback copy]) {}
    void OnPdfPrintFinished(const CefString &path, bool ok) override {
      if (callback_ != nil) {
        callback_(ok, ok ? nil : @"PrintToPDF 回報失敗");
      }
    }

   private:
    void (^callback_)(BOOL, NSString *);
    IMPLEMENT_REFCOUNTING(PdfCallback);
  };

  CefPdfPrintSettings settings;
  settings.print_background = true;
  browser->GetHost()->PrintToPDF(CefString(path.UTF8String), settings,
                                 new PdfCallback(completion));
}

@end

// MARK: - 觀測層的 C 接縫（見 include/ScopeObservation.h）

NSDictionary<NSNumber *, NSArray<NSNumber *> *> *ScopeHandshakeSnapshot(void) {
  std::lock_guard<std::mutex> lock(HandshakeMutex());
  NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *result =
      [NSMutableDictionary dictionary];
  for (const auto &entry : HandshakeTable()) {
    NSMutableArray<NSNumber *> *pids = [NSMutableArray array];
    for (int pid : entry.second) {
      [pids addObject:@(pid)];
    }
    result[@(entry.first)] = pids;
  }
  return result;
}

NSInteger ScopeHandshakeMessageCount(void) {
  return (NSInteger)g_helloMessages.load();
}

NSInteger ScopeHandshakeMismatchCount(void) {
  return (NSInteger)g_helloMismatches.load();
}

void ScopeHandshakeReset(void) {
  std::lock_guard<std::mutex> lock(HandshakeMutex());
  HandshakeTable().clear();
  g_helloMessages = 0;
  g_helloMismatches = 0;
}

void ScopeHandshakeRemovePID(int pid) {
  std::lock_guard<std::mutex> lock(HandshakeMutex());
  for (auto &entry : HandshakeTable()) {
    entry.second.erase(pid);
  }
}

void ScopeHandshakeForgetBrowser(int browserID) {
  std::lock_guard<std::mutex> lock(HandshakeMutex());
  HandshakeTable().erase(browserID);
}
