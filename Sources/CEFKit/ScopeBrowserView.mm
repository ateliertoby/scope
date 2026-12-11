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

/// renderer 非正常結束的累計次數。定義在 `ScopeEngine.mm`，兩個檔共用。
extern std::atomic<int> g_rendererTerminations;

// MARK: - 選單情境的鍵

NSString *const ScopeContextMenuKeyLinkURL = @"linkURL";
NSString *const ScopeContextMenuKeyImageURL = @"imageURL";
NSString *const ScopeContextMenuKeyX = @"x";
NSString *const ScopeContextMenuKeyY = @"y";

// Swift 那邊的 `ContextMenuCommand` 寫死 26501–26505（它看不到 CEF 的標頭）。
// 這裡把「那個假設」釘在編譯期：CEF 換版若改了 user 區間的起點，
// 這一行會令編譯失敗，而不是等到使用者右鍵時觸發一個無關的命令。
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
  // 頁面可以送出任意 bytes；無效的 UTF-8 會回 nil，不要讓它變成 nil 傳出去。
  return result != nil ? result : @"";
}

/// 把 CEF 的錯誤碼翻譯成人看得懂的一行。
///
/// `ERR_ABORTED`（-3）不是錯誤：使用者按了停止、或換頁導致舊的請求被取消，
/// 都會收到它。把它當成失敗上報，會令每個正常導航都閃一次錯誤。
static BOOL IsBenignLoadError(int errorCode) {
  return errorCode == -3 /* ERR_ABORTED */;
}

/// `SCOPE_CEF_TRACE=1` 時把建立流程印到 stderr。
///
/// 這條路徑的失敗模式很差：`CreateBrowser` 不會報錯，`OnAfterCreated` 也不會
/// 來，唯一看到的現象就是「沒有 browser」。所以留一條可以開的痕跡。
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

/// `pid` 到 tab 的映射。
///
/// 為什麼需要一層 registry 而不是只印 log：C0 的斷言要驗「每個 tab 都有 pid」
/// 「回報的 pid 真的存在」「同 site 兩個 tab 共用一個 pid」。這些用文字 grep
/// 也可以做，但那個檢查器本身會出錯（而且錯得很安靜）。放在記憶體裡讓 Swift
/// 直接讀，最少一層轉換、最少一個會壞的儀器。
///
/// 鍵是 CEF 的 `browser_id`（`CefBrowser::GetIdentifier()`），值是回報過的 pid。
/// 一個 tab 可能有多個 pid（OOPIF），一個 pid 也可能服務多個 tab（同 site）——
/// 這是 mapping 而不是 1:1，型別就應該長這樣。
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

/// 同一個 sentinel 檔（`/tmp/scope-handshake-on`）控制兩側的 log。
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
//
// 必須放在 ScopeClient 之前：client 會在 CEF 的回呼裡直接叫這些方法。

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
/// 頁面彈出 JS 對話盒（`OnJSDialog`）。由我們自己畫，理由見實作。
- (void)cefShowJSDialogOfType:(NSInteger)type
                      message:(NSString *)message
                  defaultText:(NSString *)defaultText
                     callback:(CefRefPtr<CefJSDialogCallback>)callback;
/// 導航把對話盒取消了（`OnResetDialogState`）。
- (void)cefResetJSDialogState;
/// 關掉了對話盒（使用者按了按鈕，或者 `endSheet` 被呼叫）。
- (void)cefFinishJSDialogWithSuccess:(BOOL)success input:(NSString *)input;
/// CEF 要求焦點（`OnSetFocus`）。由 client 呼叫。
- (void)cefRequestsFocus;
/// 右鍵選單（`OnBeforeContextMenu`）。由 client 呼叫。
- (NSArray<NSDictionary<NSString *, id> *> *)cefContextMenuItemsForContext:
    (NSDictionary<NSString *, id> *)context;
/// 使用者選了一個自訂項目（`OnContextMenuCommand`）。
- (BOOL)cefPerformContextMenuCommand:(NSInteger)command
                             context:(NSDictionary<NSString *, id> *)context;
/// 頁面要求開新視窗／新分頁（`OnBeforePopup`）。
- (BOOL)cefOpenURLInNewTab:(NSString *)url foreground:(BOOL)foreground;
/// 頁內搜尋結果（`OnFindResult`）。由 client 呼叫。
- (void)cefDidFindWithIdentifier:(NSInteger)identifier
                           count:(NSInteger)count
                     activeMatch:(NSInteger)activeMatchOrdinal
                           final:(BOOL)finalUpdate;
/// 下載要開始了（`OnBeforeDownload`）。回 nil 代表取消。
- (NSString *)cefDestinationForDownload:(uint32_t)downloadID
                          suggestedName:(NSString *)suggestedName
                                    url:(NSString *)url;
/// 下載進度（`OnDownloadUpdated`），順便記住取消用的回呼。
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

/// 每個請求一個實例。
///
/// CEF 對每個請求呼叫一次 `GetResourceRequestHandler`，所以「開始時間」可以直接
/// 存在實例裡，不需要用 request id 去對一張表 —— 那張表一定會漏（取消的請求
/// 沒有完成回呼），漏掉的那一筆會永遠留在記憶體裡，還會在 id 重用時接到錯的請求。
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
    // 重定向時 CEF 會再叫一次（同一個 request、同一個 handler）。
    // 每次重設開始時間，令 duration 是「最後一段」而不是整條鏈；但開始只數一次，
    // 否則一條重定向會被算成三個請求。
    started_ = std::chrono::steady_clock::now();
    if (!counted_start_) {
      counted_start_ = true;
      ScopeResourceNoteStarted();
    }
    return RV_CONTINUE;
  }

  /// 收到回應標頭。**不可以改 response，所以回 false。**
  ///
  /// 這是唯一能分開「伺服器幾時回應」與「整份文件幾時讀完」的地方。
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
    // 取消（導航打斷、window.stop()）不是「0 bytes 的正常請求」。
    // 混進去會令平均值與排行榜都失真，所以分開數。
    if (status == UR_CANCELED) {
      ScopeResourceNoteCancelled();
      return;
    }
    const auto elapsed = std::chrono::steady_clock::now() - started_;
    const double milliseconds =
        std::chrono::duration<double, std::milli>(elapsed).count();
    // 重定向之後 request 的 URL 才是最終那個。用完成時的，不要用開始時的。
    std::string url =
        request != nullptr ? request->GetURL().ToString() : std::string();
    if (url.empty()) {
      url = url_;
    }
    const int status_code = response != nullptr ? response->GetStatus() : 0;
    // received_content_length 是實際收到的 body bytes。快取命中是 0 —— 那是
    // 「量到 0」，不是「量不到」；負值才代表不知道。兩者在 Swift 那邊分開。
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
  /// 重定向會令 `OnResourceResponse` 多次觸發；只記第一次（真正的第一口位元組）。
  bool got_response_ = false;
  double ttfb_ms_ = -1;

  IMPLEMENT_REFCOUNTING(ScopeResourceRecorder);
};

/// 把 `CefContextMenuParams` 攤平成殼層看得懂的情境。
///
/// 只放「選單要用到的」兩樣。`GetLinkUrl()` 在非連結處是空字串、
/// `GetSourceUrl()` 只在 media type 是圖片時才代表圖片網址 ——
/// 這一點很容易搞錯：`GetSourceUrl()` 在其他情況是「媒體元素的來源」，
/// 不看 media type 就當成圖片會得到一個錯的網址，而錯的網址貼出來
/// 看起來完全正常。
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

/// 一個 browser 一個 client。
///
/// 只持有 view 的 weak 引用：瀏覽器的生命週期由 CEF 決定，而 view 的生命週期
/// 由 Swift 的 `CEFSurface` 決定。任何一方先消失都不應該讓另一方變成野指針。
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

  /// renderer 報上門（見 `Sources/CEFHelper/RendererBridge.mm`）。
  ///
  /// 這條路徑是 M2 歸因的唯一來源：CEF 不提供 OS pid，所以只能由 renderer
  /// 自己送。回傳 true 代表我們認領了這則訊息，CEF 不會再轉給別人。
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

    // 兩邊的 browser id 必須一致。不一致代表 renderer 記的 browser 與我們
    // 手上這個不是同一個（例如已被換掉），那筆映射就不可信 —— 寧願丟掉，
    // 也不要讓「歸因到錯的 tab」污染整份報告。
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

  /// 每個請求都會經過這裡（**IO 執行緒**）。
  ///
  /// 回傳非 null 之後 `OnBeforeResourceLoad`／`OnResourceLoadComplete` 才會被呼叫。
  /// **絕對不可以碰 `view_`** —— 那是 UI 執行緒的東西，在 IO 執行緒讀它是資料競爭，
  /// 而症狀是隨機的怪數字，不是 crash。這裡只取 `browser->GetIdentifier()`
  /// （文件保證任何執行緒可讀）。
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
    // 不要動 disable_default_handling：那是「這個請求交給 embedder 自己處理」。
    // 我們只是旁觀者，設成 true 會令整個網站載不出來。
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
    // 這是唯一能知道「renderer 靜靜死了」的地方。不做任何處理的話，CEF 會顯示
    // 「Aw, Snap!」或自動重載，主進程一切正常 —— 長時間 soak 就會得出
    // 「30 分鐘無 crash」這個錯結論。計數器是 monotonic 的，供外部斷言。
    const int total = ++g_rendererTerminations;
    SCOPETRACE("Renderer 非正常結束 status=%d error=%d（累計 %d）：%s",
               (int)status, error_code, total, error_string.ToString().c_str());
    [view_ cefRendererTerminatedWithStatus:(NSInteger)status
                                 errorCode:(NSInteger)error_code
                                   message:NSStringFromCef(error_string)];
  }

  // --- CefLifeSpanHandler ---

  /// 頁面要求開新視窗（`target="_blank"`、`window.open()`）。
  ///
  /// 回 true ＝ 由我們處理，CEF 不會建立 popup browser。
  ///
  /// 這是唯一能令這些連結進到 tab strip 的方法：CEF 的預設行為是建一個
  /// **獨立的原生 popup 視窗**（`CefWindowInfo` 沒指定 parent 時），
  /// 那個視窗不屬於 tab strip、沒有我們的網址欄，關掉主視窗時它會留下來。
  /// 實測前（C1 之前）這裡沒有任何 override，所以點 `target="_blank"` 的連結
  /// 是「按了沒有反應」—— 其實 CEF 開了一個沒有 chrome 的視窗，被我們的主視窗
  /// 蓋住或跑到螢幕外。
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

    // `window.open(url, '_self')`：使用者要的是「在同一個分頁換頁」。
    // 開新分頁會多出一個他沒有要求的 tab，而原本那一頁還停在原地。
    if (target_disposition == CEF_WOD_CURRENT_TAB) {
      if (!url.empty()) {
        [view_ loadURLString:NSStringFromCef(target_url)];
      }
      return true;
    }

    // 沒有網址的 popup：`window.open()` 之後才 `document.write` 的寫法。
    // 我們沒有辦法把它接到 tab strip 上（內容不在一個可以導航的網址裡），
    // 所以取消，並留下痕跡 —— 靜靜丟掉會令使用者覺得「按了沒反應」。
    if (url.empty()) {
      SCOPETRACE("OnBeforePopup 無網址（disposition=%d popup=%d），已取消",
                 static_cast<int>(target_disposition), popup_id);
      return true;
    }

    // 背景開（⌘ 點連結、或 `window.open(url)` 帶 background 特徵）。
    // 其餘一律前景 —— 與 Safari 一致。
    const BOOL foreground = target_disposition != CEF_WOD_NEW_BACKGROUND_TAB;
    SCOPETRACE("OnBeforePopup %s disposition=%d foreground=%d",
               url.c_str(), static_cast<int>(target_disposition), foreground ? 1 : 0);

    const BOOL handled = [view_ cefOpenURLInNewTab:NSStringFromCef(target_url)
                                        foreground:foreground];
    if (!handled) {
      // 殼層說沒有人接（例如 view 已經從視窗移除）。回 false 讓 CEF 用它的
      // 預設方式（原生 popup 視窗）—— 內容至少看得到，總好過靜靜丟掉。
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
    // **一定要回傳 true。**
    //
    // 回傳 false 等於叫 CEF 走標準流程，而 CEF 的標準流程是對 browser 的
    // 頂層父視窗發 `performClose:`（`cef_life_span_handler.h` 的原文寫明）。
    // 我們的父視窗就是整個 app 的主視窗 —— 於是「關一個分頁」變成
    // 「關掉主視窗」，AppKit 再判定「最後一個視窗已關閉」而結束 app。
    // 症狀：關分頁後 app 直接消失，而且**沒有 crash report**（因為不是 crash）。
    //
    // 回傳 true 之後，我們有責任盡快拆掉 browser 的視圖（見
    // `scheduleViewTeardown`）；不拆的話 browser 會停在半關閉狀態，
    // `OnBeforeClose` 永遠不來。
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
    // `SCOPE:` 前綴是我們自己的回程通道（見 probeJavaScript:）。
    // 認領了它就要回 true，否則 CEF 會把它當一般 console 訊息再寫一次 log。
    if ([text hasPrefix:@"SCOPE:"]) {
      [view_ cefProbeResult:text];
      return true;
    }
    // M4 M2：warning/error 交給殼層收集（給 Agent bridge）。仍然回 false，
    // CEF 對這條訊息的正常處理不變。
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

  /// 頁面要求焦點（例如使用者在元素之間 Tab、或 JS 呼叫 `element.focus()`）。
  ///
  /// 一定要回 false：true 代表「取消」這次焦點請求。真正的 AppKit 動作
  /// （把 first responder 交給 CEF 的 view）在 `cefRequestsFocus` 裡做。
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

  /// 頁面把焦點交出去（在最後一個元素再按 Tab）。
  ///
  /// C2 只記錄，不搬焦點：把焦點移到分頁條需要一條完整的鍵盤導航路徑，
  /// 那是 M1.5（Tab 循環）的事。現在搬反而會令使用者「按 Tab 就跳出網頁」。
  void OnTakeFocus(CefRefPtr<CefBrowser> browser, bool next) override {
    CEF_REQUIRE_UI_THREAD();
    SCOPETRACE("OnTakeFocus next=%d", next ? 1 : 0);
  }

  // --- CefContextMenuHandler ---

  /// 右鍵選單。**在 CEF 已經填好的預設選單前面插隊**，不清空它。
  ///
  /// 為甚麼不清空：預設選單含剪下／複製／貼上／上一頁／重新載入，那些命令的
  /// 正確性由 Chromium 負責（輸入框、選取範圍、拼字建議、可編輯元素的細節）。
  /// 自己重寫一份等於把一堆驗過的邊界情況換成沒人驗過的實作，而症狀會是
  /// 「大部分時候對，偶爾貼上變成貼錯地方」—— 最難查的一種。
  ///
  /// 所以我們只補 CEF 沒有的四項（連結／圖片相關），並加一條分隔線把它們
  /// 與預設項目分開。空白處不插任何東西（回傳空陣列）。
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
      // `atEnd`（檢查元素）：接在預設選單最後，前面一條分隔線。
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
      // 沒有分隔線的話，我們那四項會看起來像預設選單的一部分。
      model->InsertSeparatorAt(index);
    }
    SCOPETRACE("OnBeforeContextMenu 插入 %zu 個自訂項目（link=%d image=%d）",
               index, context[ScopeContextMenuKeyLinkURL] != nil,
               context[ScopeContextMenuKeyImageURL] != nil);
  }

  /// 使用者選了一個命令。
  ///
  /// 低於 `MENU_ID_USER_FIRST` 的是 CEF 的預設命令（剪下／複製／貼上／上一頁…），
  /// 一律回 false 讓 CEF 自己執行 —— 那條路徑是 Chromium 實作的，
  /// 比我們自己呼叫 `browser->GoBack()` 可靠。
  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id,
                            EventFlags event_flags) override {
    CEF_REQUIRE_UI_THREAD();
    if (command_id < MENU_ID_USER_FIRST) {
      return false;
    }
    // 用同一個 `params` 重建情境。CEF 文件保證它與 OnBeforeContextMenu 那次
    // 的值相同，所以「選單顯示的網址」與「執行時用的網址」必定一致 ——
    // 若兩邊各自重新讀一次頁面狀態，「選單開著的時候頁面換了」就會用錯網址。
    NSDictionary<NSString *, id> *context =
        params != nullptr ? ContextFromParams(params) : nil;
    const BOOL handled = [view_ cefPerformContextMenuCommand:command_id context:context];
    SCOPETRACE("OnContextMenuCommand id=%d handled=%d", command_id, handled ? 1 : 0);
    return handled;
  }

  // --- CefFindHandler ---

  /// 頁內搜尋的結果。
  ///
  /// 同一次搜尋會回報多次（`finalUpdate == false` 之後還有），而且在打字時
  /// 多個搜尋會交錯 —— 這裡**不做任何過濾或合併**，原樣交給殼層。
  /// 「哪一個回報才算數」是 `FindState.apply` 的責任（它手上有 identifier
  /// 的單調檢查，這裡沒有那個上下文，硬做就會把兩件事混在一起）。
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

  /// 下載開始之前問路徑。
  ///
  /// 兩種「不繼續」的寫法，意義不同，我們選第二種：
  /// - `return false`：交給 CEF 的預設處理。Alloy 模式下預設就是取消，
  ///   但**沒有任何回呼**告訴我們它取消了 —— 使用者見到「按了下載但甚麼都沒發生」。
  /// - `return true` 但**不呼叫** `Continue`：CEF 文件明言這等於取消，
  ///   而我們自己知道為甚麼（留下了 trace）。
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

  /// 下載進度。
  ///
  /// 文件明言這個回呼可能在 `OnBeforeDownload` **之前**就到，所以殼層
  /// 要能接受「未知的 id」。這裡也順便把 `callback` 交給 view 保管 ——
  /// 取消只能經它，而它只在回呼裡出現。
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

  /// 頁面彈出 `alert`／`confirm`／`prompt`。
  ///
  /// **回 true（自己畫）而不是 false（用 CEF 預設）**，理由有三個，都不是風格問題：
  ///
  /// 1. 預設實作由 CEF 自己 `runModal`，它會**卡住主執行緒**直到使用者按下按鈕。
  ///    而休眠掃描、心跳、逾時全部在主執行緒上 —— 一個沒人理會的 `alert`
  ///    （廣告、無限迴圈）會令整個 app 停住，而不是只停住那一個分頁。
  /// 2. 預設實作**不會通知我們任何事**：沒有「開了」也沒有「關了」。
  ///    而「有 modal 開著」正是休眠的守衛之一，而 `CloseBrowser` 遇上 modal
  ///    會靜靜地不完成 —— 於是那個分頁永遠不會休眠，每 30 秒重試一次。
  /// 3. 自己要畫，才有辦法在診斷裡「按掉它」。預設對話盒在 CEF 的進程裡，
  ///    我們連它的 NSWindow 都拿不到。
  ///
  /// modeless 而不是 modal：sheet 掛在視窗上，主執行緒照樣跑。代價是
  /// 分頁的 JS 仍然被阻塞（那是 `alert()` 的語義，不是我們的選擇）。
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

  /// `onbeforeunload`（使用者關分頁／離開有未提交內容的頁）。
  ///
  /// **維持 CEF 預設**（回 false）。理由：休眠走 `CloseBrowser(true)`
  /// （force_close），這條路徑根本不會被觸發；而關分頁時那一問是使用者
  /// 真的要做決定的事，交給系統的對話盒處理最穩。它走不到我們這裡，
  /// 所以它不是休眠守衛的一部分。
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString &message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    CEF_REQUIRE_UI_THREAD();
    return false;
  }

  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    // 導航會取消任何 pending 的對話盒。不接手 callback 的話，頁面會永遠
    // 等一個不會來的答案（`alert()` 之後的程式碼永不執行）。
    [view_ cefResetJSDialogState];
  }

  // 由 view 讀取。CEF 的文件要求關閉之後清空所有引用，見 OnBeforeClose。
  CefRefPtr<CefBrowser> browser_;

 private:
  __weak ScopeBrowserView *view_;

  IMPLEMENT_REFCOUNTING(ScopeClient);
};

// MARK: - CDP 觀察者（M7 M1）

/// 背景收 CDP 事件與方法結果。不開 DevTools 視窗、不影響人類自己開的那一個。
///
/// 只持有 view 的 weak 引用（理由同 `ScopeClient`）。事件在這裡就先過濾：
/// `Network.dataReceived` 之類的高頻事件不值得複製 bytes 再丟給 Swift 解析。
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
    // 事件訂閱隨之取消；下一次導航開始時重新 enable。
    [view_ cefDevToolsAgentDetached];
  }

 private:
  __weak ScopeBrowserView *view_;

  IMPLEMENT_REFCOUNTING(ScopeDevToolsObserver);
};

// MARK: - view 的實作

/// 想要的視口模擬（不論 browser 建立了沒有）。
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

  /// 建立那一刻的 browser id。**不可以在 `OnBeforeClose` 之後才去問** ——
  /// `ScopeClient::OnBeforeClose` 會先把 `browser_` 設成 null 才回呼這裡，
  /// 那時 `[self browser]` 已經是 null，id 就變 0（第一版就是這樣，
  /// 清理碼寫了但永遠不會執行）。
  NSInteger _identifierOnCreate;
  NSString *_pendingURL;
  NSString *_pageTitle;
  NSString *_pageURL;

  /// download id → 取消用的回呼。只在 UI 執行緒讀寫。
  ///
  /// 為甚麼要自己保管：`Cancel()` 只能經 `CefDownloadItemCallback`，而它
  /// 只在 `OnDownloadUpdated` 出現。CEF 文件容許把它留到之後再呼叫
  /// （那正是「非同步取消」的用法），所以留著是文件支援的做法，不是僥倖。
  std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> _downloadCallbacks;

  /// 有人在 browser 建立之前就要了焦點。`OnAfterCreated` 之後補做。
  BOOL _pendingFocus;

  /// 視口模擬。browser 建立之前設定的，由 `OnAfterCreated` 補做。
  ScopeViewportEmulation _viewport;

  /// M7 M1：CDP 觀察者的註冊（放手 = 取消註冊）與待答的方法呼叫（message id → 回呼）。
  CefRefPtr<CefRegistration> _devToolsRegistration;
  NSMutableDictionary<NSNumber *, void (^)(NSString *)> *_devToolsCallbacks;
  /// agent 曾經 detach：事件訂閱已失效，要重新 enable。
  BOOL _devToolsNeedsEnable;
  /// CDP 的初始設定已經生效（或放棄等待），可以開始導航。在那之前網址留在 `_pendingURL`。
  BOOL _devToolsReady;
  /// 第一個真正的頁面 commit 之後，要把起始的 `about:blank` 從歷史拿走。
  BOOL _dropInitialBlankEntry;

  /// 診斷查詢的回程：`console.log('SCOPE:<token>:<payload>')`。
  NSInteger _probeToken;
  NSMutableDictionary<NSNumber *, void (^)(NSString *)> *_probeCallbacks;

  /// 正開著的 JS 對話盒（M3 C5）。
  ///
  /// 為甚麼要自己保管這個 callback：CEF 的預設對話盒是它自己畫的，畫完、
  /// 使用者按了之後 callback 由它呼叫 —— 我們**收不到任何通知**。
  /// 而「有沒有一個 modal 開著」正是休眠最關鍵的守衛之一（`CloseBrowser`
  /// 遇上 modal 會卡住）。自己畫才有明確的「開了」與「關了」兩個時刻。
  CefRefPtr<CefJSDialogCallback> _jsDialogCallback;
  NSWindow *_jsDialogSheet;
  BOOL _jsDialogOpen;
  /// 這個 browser 出現過幾次對話盒（單調遞增，診斷用）。
  NSInteger _jsDialogCount;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
  self = [super initWithFrame:frameRect];
  if (self) {
    // 這個 view 只是 CEF 視圖的容器。明確 layer-backed 是為了跟
    // ContentContainerView（wantsLayer = YES）一致 —— M0 的 z-order 教訓：
    // layer-backed 與非 layer-backed 混在同一棵樹，會出現「frame 正確但
    // 完全不繪製」的鬼故事。
    self.wantsLayer = YES;
    self.autoresizesSubviews = YES;
    _probeCallbacks = [NSMutableDictionary dictionary];
    _devToolsCallbacks = [NSMutableDictionary dictionary];
    _jsDialogCount = 0;
  }
  return self;
}

- (void)dealloc {
  // 正常流程是 surface 先呼叫 closeBrowser，等 OnBeforeClose 之後才放手。
  // 走到這裡還帶著活著的 browser，代表有人漏了那一步 —— 這樣 CEF 之後會
  // 用一個已銷毀的 client 回呼。所以補救一次，並且只在引擎還活著時碰 CEF
  // （app 結束時 CefShutdown 已經跑過，那時碰任何 CEF 物件都會 crash）。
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
  // 只有 UI 執行緒可以問（文件明言）。`GetVisibleNavigationEntry` 可能是
  // null（about:blank、剛導航、browser 剛建立），那種情況回 NO —— 未知
  // 由 Swift 那一層決定要當成甚麼，這一層只講「有／沒有」。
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
  // `_creating` 不是多餘的：CreateBrowser 是非同步的，`OnAfterCreated` 之前
  // 又會再被叫一次（viewDidMoveToWindow + engineDidStart），沒有這個旗標就會
  // 建立兩個 browser。
  if (_browserCreated || _creating || _closing) {
    return;
  }
  if (![ScopeEngine isRunning]) {
    return;
  }
  // 一定要等宿主 view 進了 window 才建立。
  //
  // 在 window 之前建立，`CreateBrowser` 不會報錯、也不會 crash，就只是
  // 靜靜地永遠不回來 —— 症狀是「引擎在跑、surface 在、但 created=N」。
  // 所以這裡把它變成硬條件，真正的觸發點是 `viewDidMoveToWindow:`。
  if (self.window == nil) {
    SCOPETRACE("createBrowserIfNeeded: 尚未進入 window，延後");
    return;
  }

  _client = new ScopeClient(self);

  CefWindowInfo windowInfo;
  const int width = MAX(1, (int)NSWidth(self.bounds));
  const int height = MAX(1, (int)NSHeight(self.bounds));
  // 第三個參數是 NSView*：CEF 會把自己建立的原生 view 掛成它的子視圖。
  windowInfo.SetAsChild((__bridge void *)self, CefRect(0, 0, width, height));

  CefBrowserSettings settings;
  // 白色而不是預設黑：第一帧之前要先有底色，否則載入時會閃一下黑。
  settings.background_color = 0xFFFFFFFF;

  // 一律先開空白頁，排隊的網址留在 `_pendingURL`。
  //
  // CDP 要等 `OnAfterCreated` 才送得出。直接用目標網址開的話，快的頁面（localhost）
  // 在 `Network.enable` 生效之前已經送完 HTML／CSS／字型的請求（`scope-ctx net` 看不到），
  // 視口模擬也來不及換 UA。真正的導航由 `markDevToolsReady` 送出。
  const std::string initialURL = "about:blank";

  SCOPETRACE("CreateBrowser url=%s bounds=%dx%d window=%s",
             initialURL.c_str(), width, height,
             self.window != nil ? "Y" : "N");
  _creating = YES;
  const bool created = CefBrowserHost::CreateBrowser(
      windowInfo, _client, CefString(initialURL), settings, nullptr, nullptr);
  SCOPETRACE("CreateBrowser 回傳 %s", created ? "true" : "false");
}

/// 拆掉 CEF 掛在我們身上的子視圖，這是「view/view 階層 tear-down」的那一步。
///
/// 不可以直接在 `DoClose` 裡面拆：那時 CEF 正在用那個視圖。要排到下一輪 run loop。
///
/// **用 `CFRunLoopPerformBlock` 而不是 `dispatch_async(main queue)`。**
/// 實測（`SCOPE_CLOSE_TAB_AFTER`，8 次）：排入主隊列的 block 有時永遠不會執行，
/// 於是 `OnBeforeClose` 不來、分頁停在半關閉狀態。修前 pre-C5 的版本一樣會發生
/// （0/2/2/2/1 次），所以不是後來的改動造成的 —— 這是這一條路徑本身的問題。
///
/// 原因：我們的訊息泵是 `CefRunMessageLoop()`，不是 `NSApp.run()`。CEF 自己跑
/// run loop 的時候，主 dispatch queue 的抽水時機沒有保證；而
/// `CFRunLoopPerformBlock` 直接把 block 掛在 run loop 的下一次迭代，
/// 不經過 dispatch 的抽水，`CFRunLoopWakeUp` 則保證它不會等在那裡。
///
/// 這一段錯的代價很隱蔽：畫面看起來正常（分頁已經從 tab strip 消失），
/// 但 CEF 那邊的 browser 沒有關完，而 `SCOPE_CLOSE_TAB_AFTER` 只會在
/// **隨機幾次** 裡紅一條 —— 正是最容易被當成「偶然」而忽略的那種。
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
    // 建立途中已經被要求關閉（關分頁／退出）。不要走「就緒」流程，
    // 直接關掉；`OnBeforeClose` 會把 client 釋放。
    SCOPETRACE("OnAfterCreated 時已在關閉，直接關掉");
    CefRefPtr<CefBrowser> browser = [self browser];
    if (browser != nullptr) {
      browser->GetHost()->CloseBrowser(true);
    }
    return;
  }

  [self adoptCefSubviews];
  [self notifyWasResized];

  // M7 M1：要在任何導航之前，第一個請求與第一個錯誤才收得到。
  int lastSetupID = [self startDevToolsObserver];

  // 要在任何導航之前：第一個請求就應該帶手機 UA。
  if (_viewport.active) {
    const int viewportID = [self applyViewportEmulation];
    // 觀察者註冊失敗（0）就收不到任何回覆，不要等。
    lastSetupID = lastSetupID != 0 ? viewportID : 0;
  }

  // 排隊的網址等最後一個設定方法有回覆才載入。
  [self waitForDevToolsSetup:lastSetupID];

  // 有人在建立之前就要了焦點（開新分頁的常見順序）。
  if (_pendingFocus) {
    [self focusContent];
  }

  [self.delegate scopeBrowserDidCreate:keepAlive];
}

/// CEF 建立的子視圖要在父視圖尺寸變化時跟著變。
///
/// `WasResized()` 只告訴 CEF「你的宿主變了」，它不一定會同步改自己的 frame；
/// 明確設定 autoresizingMask 可以避免第一次 resize 之後內容只佔左上角。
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
  // 這是 browser 真正的建立時機：分頁被放進視窗之後。
  // 引擎晚於視窗就緒時，由 `engineDidStart` 再叫一次，兩邊都是幂等的。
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
    // 引擎未就緒、browser 未 created、或 CDP 未設定好：排隊，`markDevToolsReady` 會送出。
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
  // 沒有 parent 的 `CefWindowInfo`：CEF 在 macOS 上會建一個獨立的原生視窗
  // （macOS 沒有 `SetAsPopup`）。client 給 nullptr ＝ 用 CEF 預設的 handler，
  // 不經我們的 ScopeClient —— DevTools 不應該進 tab strip、也不應該被記帳。
  // 已經開著時 CEF 只會把它帶到前面（並改檢查新的點）。
  CefWindowInfo windowInfo;
  CefString(&windowInfo.window_name) = "Scope DevTools";
  CefBrowserSettings settings;
  const CefPoint inspect = (point.x >= 0 && point.y >= 0)
      ? CefPoint((int)point.x, (int)point.y) : CefPoint();
  SCOPETRACE("ShowDevTools inspect=%d,%d", inspect.x, inspect.y);
  browser->GetHost()->ShowDevTools(windowInfo, nullptr, settings, inspect);
}

// MARK: - 視口模擬（M6 M1）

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
    // 從來沒有模擬過：不要為了「清空」而開一個 CDP session。
    return;
  }
  _viewport = ScopeViewportEmulation();
  [self applyViewportEmulation];
}

/// 把 `_viewport` 送給引擎。browser 未建立就不做，`cefDidCreateBrowser` 會補。
/// 回傳最後一個方法的 message id（0 ＝ 沒有送出）。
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
  // macOS 的 `CefWindowHandle` 就是 NSView*（`internal/cef_types_mac.h` 寫明
  // 「Actually NSView*」）。
  return (__bridge NSView *)browser->GetHost()->GetWindowHandle();
}

- (void)focusContent {
  CefRefPtr<CefBrowser> browser = [self browser];
  NSView *target = [self cefContentView];

  if (browser == nullptr || target == nil) {
    // browser 未建立：記下來，`cefDidCreateBrowser` 之後補做。
    // 這條路很常見 —— 開新分頁時焦點要求往往比 `OnAfterCreated` 更早到。
    _pendingFocus = YES;
    SCOPETRACE("focusContent: browser 未就緒，延後");
    return;
  }

  [self cefRequestsFocus];
  browser->GetHost()->SetFocus(true);
}

/// 只做「把它變成 first responder」，不碰 `SetFocus`。
///
/// `OnSetFocus` 是由 CEF 發起的（renderer 已經認為自己有焦點），那時再叫
/// `SetFocus(true)` 會多一次來回；而 `focusContent` 是由我們發起的，兩者都要。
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
    // SCOPETRACE 是 fprintf，不支援 %@，所以先轉 UTF8 再印。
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
    // 與 `loadURLString:` 不同，這裡**不排隊**：搜尋是使用者此刻的動作，
    // 排到「頁面建立完成」才做的話，會在幾秒後突然跳到一個他已經忘了的查詢，
    // 而且畫面會動 —— 看起來像自己跳頁。
    SCOPETRACE("findText: browser 未就緒，忽略");
    return;
  }
  const std::string query = text.length > 0 ? std::string(text.UTF8String) : std::string();
  SCOPETRACE("findText \"%s\" forward=%d findNext=%d", query.c_str(), forward ? 1 : 0,
             findNext ? 1 : 0);
  // 空字串對 CEF 的語義是「停止搜尋」，但高亮不會清掉 —— 所以殼層在
  // 清空輸入框時走的是 `stopFindingWithSelectionCleared:`，不是這裡傳空字串。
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

// MARK: - CDP（M7 M1）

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

/// `ExecuteDevToolsMethod` 是非同步的：緊接著 `LoadURL` 會跑在 `Network.enable` 前面。
/// 等 `messageID`（最後一個設定方法）的回覆才放行導航；送不出（0）、agent detach、
/// 逾時都一樣放行 —— 少收幾個請求，好過分頁永遠停在空白頁。
- (void)waitForDevToolsSetup:(int)messageID {
  if (messageID == 0) {
    [self markDevToolsReady];
    return;
  }
  __weak ScopeBrowserView *weakSelf = self;
  _devToolsCallbacks[@(messageID)] = ^(NSString *) {
    // 下一輪 run loop 才導航：這裡仍在 Chromium 派發 CDP 訊息的途中，直接 `LoadURL`
    // 會重入它的 observer list（實測：cef.log 的 `observer_list.h` Check failed）。
    CFRunLoopRef runLoop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(runLoop, kCFRunLoopCommonModes, ^{
      [weakSelf markDevToolsReady];
    });
    CFRunLoopWakeUp(runLoop);
  };
  // 用 run loop 的 timer 而不是 `dispatch_after`：主 dispatch queue 在 `CefRunMessageLoop`
  // 之下不保證抽水（見 `scheduleViewTeardown`），而這是導航的最後保險。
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

/// 起始的 `about:blank` 是我們的實作細節，不是使用者到過的頁：留在歷史裡，新開與
/// 還原的分頁就會有一個通往空白頁的「上一頁」（D9 要求還原之後 `canGoBack == NO`）。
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

/// `Runtime.enable` + 帶固定緩衝上限的 `Network.enable`（body 只在這個上限內可取回，
/// 不破壞 G5 的記憶體紀律）。回傳 `Network.enable` 的 message id（0 ＝ 沒有送出）。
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

  // 沒有回覆也要有回覆（agent detach 時結果不會送達）。
  __weak ScopeBrowserView *weakSelf = self;
  const NSTimeInterval wait = MAX(0.05, timeout);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [weakSelf cefDevToolsMethodResult:messageID resultJSON:nil];
                 });
}

/// 回呼只會被叫一次：結果、逾時、關閉三者誰先到誰算。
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

// MARK: - Agent 原生輸入（M5 M2）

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
  CefMouseEvent ev;
  ev.x = (int)x;
  ev.y = (int)y;
  ev.modifiers = 0;
  host->SendMouseWheelEvent(ev, (int)deltaX, (int)deltaY);
  return YES;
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
  // 使用 CDP Input.dispatchKeyEvent：在背景隱藏分頁與未聚焦視窗一樣生效，
  // 不搶 macOS 視窗焦點、也不經過 NSApplication.sendEvent。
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
  // 使用 CDP Input.insertText：整段 Unicode（含中文／emoji）原子提交，
  // 在背景隱藏分頁與未聚焦視窗都正常觸發 Blink beforeinput／input。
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
  // 空字串的 suggested_name 真的會出現（`Content-Disposition: attachment`
  // 而沒有 filename）。給一個看得出是「不知道叫甚麼」的名字，而不是讓
  // 之後的建檔失敗 —— 失敗發生在下載開始之後，使用者只見到「下載失敗」。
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
  // 只在「還在跑」的時候留住回呼：完成之後留著等於把 CEF 的物件鎖在記憶體裡，
  // 而下載清單會一直長大。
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
    // 已完成或從未收到更新。不是錯誤：使用者可能在最後一刻按了取消。
    SCOPETRACE("cancelDownload id=%u 沒有回呼（已完成？）", downloadID);
    return;
  }
  // 先搬出來再 erase：erase 可能令它成為最後一個引用，之後就不應該再用它。
  CefRefPtr<CefDownloadItemCallback> callback = it->second;
  _downloadCallbacks.erase(it);
  if (callback != nullptr) {
    SCOPETRACE("cancelDownload id=%u", downloadID);
    callback->Cancel();
  }
}

// MARK: - 關閉

- (BOOL)didClose {
  // `_browserCreated` 在建立之前也是 NO，所以要一併看 `_closing`：
  // 「從來沒有建立過」與「建立過然後關掉了」是兩件事。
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
      // `CreateBrowser` 已送出但 `OnAfterCreated` 未到。
      //
      // **不可以現在拆 client**：CEF 手上還有那個指標，之後會對它回呼
      // `OnAfterCreated`，屆時就是 use-after-free（實測退出碼 139）。
      // 改成等 `cefDidCreateBrowser` 看到 `_closing` 再關。
      SCOPETRACE("closeBrowser: 建立中，延後到 OnAfterCreated");
      return;
    }
    // 從未建立（或引擎根本沒起來）就不用等 OnBeforeClose。
    [self cefDidCloseBrowser];
    return;
  }
  browser->GetHost()->CloseBrowser(true);
}

- (void)cefDidCloseBrowser {
  SCOPETRACE("cefDidCloseBrowser");
  // 有對話盒開著就一併收掉：browser 已經不在了，那個 sheet 按下去之後
  // 會對一個已釋放的 browser 執行 callback。
  [self cefResetJSDialogState];
  // ARC：整個方法期間保住 self，否則 delegate 回呼裡放手最後一個引用時，
  // 會在執行中的方法裡把自己 dealloc 掉。
  ScopeBrowserView *keepAlive = self;
  _creating = NO;
  _browserCreated = NO;

  // 忘掉這個 browser 的握手映射。用建立時記下的 id，不是現在去問 ——
  // `OnBeforeClose` 已經把 `browser_` 清成 null 了（見 `_identifierOnCreate`）。
  // 不做這一步，地圖會隨開關一直長大，日後 bid 重用時會接到錯的分頁。
  if (_identifierOnCreate != 0) {
    ScopeHandshakeForgetBrowser((int)_identifierOnCreate);
    _identifierOnCreate = 0;
  }

  // M7 M1：取消 CDP 觀察者；還在等結果的呼叫一律回 nil（不會再有答案）。
  _devToolsRegistration = nullptr;
  [self failPendingDevToolsCallbacks];
  _devToolsReady = NO;
  _dropInitialBlankEntry = NO;

  if (_client != nullptr) {
    _client->browser_ = nullptr;
  }
  _client = nullptr;
  _pendingURL = nil;
  // 這個 view 的 browser 已經走了，留著下載的回呼只會鎖住 CEF 的物件。
  // **不取消下載**：Chromium 的下載不屬於任何一個 browser，關掉分頁
  // 不應該令下載停 —— 那正是「下載比 tab 長命」的意思。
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
  // 沒有 delegate 就一個都不插：CEF 的預設選單照常顯示。
  // 回 nil 而不是空陣列會令上面的 `items.count` 也不成立，但兩者在
  // ObjC 訊息傳給 nil 時是同一件事；這裡明確回空陣列以免混淆。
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

// MARK: - JS 對話盒（M3 C5）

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

  // 已經有一個開著（同一個 browser 的 JS 已被阻塞，正常不會發生）：
  // 直接當「使用者按了取消」，不要把第二個 sheet 疊上去 —— 疊上去之後
  // `dismissOpenJSDialog` 只收得走最上面那一個，而下層那個會永遠留在畫面。
  if (_jsDialogOpen) {
    SCOPETRACE("JS 對話盒：已經有一個開著，直接回取消");
    callback->Continue(false, CefString(""));
    return;
  }

  NSWindow *window = self.window;
  if (window == nil) {
    // 沒有視窗就畫不出來。**不可以靜靜地不回應** —— 那會令頁面的 JS
    // 永遠停在 alert() 那一行，而症狀只是「這一頁不會動」。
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

/// 由 completion handler 呼叫 —— **唯一**會執行 `CefJSDialogCallback` 的地方。
///
/// 為甚麼只留在這裡：`dismissOpenJSDialog` 是「按第一個按鈕」，它走
/// `endSheet`，而 `endSheet` 會令 completion handler 跑。若兩邊都執行
/// callback，CEF 會收到兩次 `Continue`（第二次是 undefined behaviour）。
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
  // 導航把對話盒取消了。callback 由 CEF 丟棄，所以**不**執行它；
  // 先把狀態清掉，completion handler 之後跑進來就會見到 `_jsDialogOpen == NO`。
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

  // `String(expr)` 而不是 `expr`：讓 `undefined`／物件都變成可讀字串，
  // 而且 `console.log` 只收字串時行為一致。
  NSString *script = [NSString stringWithFormat:
      @"(function(){try{console.log('SCOPE:%ld:'+String(%@));}"
       "catch(e){console.log('SCOPE:%ld:__ERR__'+e.message);}})()",
      (long)token, expression, (long)token];
  frame->ExecuteJavaScript(CefString(script.UTF8String), CefString(""), 0);

  // 沒有回覆也要有回覆，否則診斷工具會靜靜卡住。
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
  // M4 M3：`SCOPE:PIN:<json>`。一定要在 integerValue 之前認：
  // `@"PIN".integerValue == 0`，會撞上 token 0（捲動回報）。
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

  // token 0 是保留的：**沒有人問**的回報（頁面的 scroll 監聽器）。
  // `probeJavaScript` 的 token 由 1 起，所以兩者不會撞。
  //
  // 為什麼不給它一個普通 token：普通 token 的回呼只會被叫一次然後被丟掉，
  // 而這個通道是同一個頁面一輩子都在用的 —— 用回呼表會漏、會長大。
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
