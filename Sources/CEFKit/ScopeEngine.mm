#import "ScopeCEF.h"
// 一定要 import 這個（不只是補一個 `extern "C"`）：它同時讓編譯器檢查
// 「宣告的簽名」與「定義的簽名」一致。少了它，這裡的定義會用 C++ 的名字
// 修飾，Swift 找 C 符號就找不到 —— 症狀是連結期 Undefined symbols，
// 而編譯完全沒有警告（這個標頭的檔頭已經寫過一次同樣的教訓）。
#include "include/ScopeObservation.h"

#include "include/cef_app.h"
#include "include/cef_version.h"
#include "include/wrapper/cef_library_loader.h"

#include <atomic>
#include <cstdio>
#include <ctime>
#include <string>
#include <vector>

#include <libproc.h>
#include <sys/proc_info.h>

/// renderer 非正常結束的累計次數。
///
/// 放在全域（而非 `namespace {}` 內）是刻意的：`ScopeBrowserView.mm` 的
/// `ScopeClient::OnRenderProcessTerminated` 要 `extern` 它。用 atomic 是因為
/// crash 回報可能來自非 UI 執行緒 —— 雖然 CEF 標頭寫明這個回呼在 UI thread，
/// 但計數器本身沒有理由依賴那個假設。
std::atomic<int> g_rendererTerminations{0};

/// 給 Swift 的 CEF 版本字串。`CEF_VERSION` 是 `cef_version.h` 的編譯期常數，
/// 所以這個函式沒有 runtime 成本，也不會與 framework 的實際版本混淆。
const char *ScopeEngineVersion(void) { return CEF_VERSION; }

namespace {

/// CefScopedLibraryLoader 必須活到 process 結束：它持有 dlopen 的 handle，
/// 解構時會 dlclose。所以放 static，不用區域變數。
CefScopedLibraryLoader *g_loader = nullptr;

/// CefMainArgs 需要 char**，所以字串本體也要活著。
std::vector<std::string> g_argStorage;
std::vector<char *> g_argv;

bool g_initialized = false;
NSString *g_logPath = nil;

/// 極簡 CefApp。
///
/// C0 只要求 `CefInitialize` 接受它。command line 的調整集中在
/// `OnBeforeCommandLineProcessing`，之後要關功能、開 trace 都在這裡加，
/// 不要在 Swift 側散落。
class ScopeApp : public CefApp {
public:
  void OnBeforeCommandLineProcessing(
      const CefString &process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    // 開發期不要被 keychain 授權彈窗卡住啟動。M5 做密碼整合時要拿掉。
    command_line->AppendSwitch("use-mock-keychain");

    // 之後要關的功能（背景預熱、tab discarding 的預設策略）加在這裡，
    // 不要散落到 Swift 側 —— 那些是引擎的行為，不是殼的行為。
    (void)process_type;
  }

private:
  IMPLEMENT_REFCOUNTING(ScopeApp);
};

/// 由 NSProcessInfo 重建 argv。
///
/// 不用 Swift 傳 `CommandLine.unsafeArgv` 進來：那條路要處理指標可空性與
/// C 字串生命週期，換來的只是省一次複製。CEF 要的只是開關字串。
void BuildArgs() {
  if (!g_argv.empty()) {
    return;
  }
  for (NSString *arg in [NSProcessInfo processInfo].arguments) {
    const char *utf8 = arg.UTF8String;
    g_argStorage.emplace_back(utf8 != nullptr ? utf8 : "");
  }
  for (auto &s : g_argStorage) {
    g_argv.push_back(const_cast<char *>(s.c_str()));
  }
}

NSString *DefaultLogPath() {
  NSString *base = [@"~/Library/Logs/Scope" stringByExpandingTildeInPath];
  [[NSFileManager defaultManager] createDirectoryAtPath:base
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return [base stringByAppendingPathComponent:@"cef.log"];
}

/// 自進程啟動（含 dyld）以來的毫秒數。原點與 Swift 的 `StartupTrace` 相同
/// （`proc_pidinfo` 的 `pbi_start_tvsec/usec`），所以這裡的數字可以直接
/// 與 `[startup] 引擎初始化完成 N ms` 那條對照。
double SinceProcessStart() {
  static double origin = [] {
    struct proc_bsdinfo info;
    int size = sizeof(info);
    int got = proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size);
    if (got != size) {
      return 0.0;
    }
    return (double)info.pbi_start_tvsec + (double)info.pbi_start_tvusec / 1e6;
  }();
  struct timeval now;
  gettimeofday(&now, nullptr);
  double current = (double)now.tv_sec + (double)now.tv_usec / 1e6;
  return origin > 0.0 ? (current - origin) * 1000.0 : 0.0;
}

/// 印一段的累計與增量。
///
/// 為什麼要分段：`SCOPE_STARTUP_TRACE` 只有一個「引擎初始化完成」里程碑，
/// 它把三件完全不同的事壓成一個數字 —— `dlopen` 341MB 的 framework
/// （受 page cache／磁碟狀態影響，屬於環境）、`CefExecuteProcess`
/// （主進程正常拿到 -1，幾乎 0）、以及 `CefInitialize`（真正的工作）。
/// 混在一起時，「引擎 850ms」分不出是**我們的 handler 拖慢了初始化**，
/// 還是**這部機這一刻的磁碟冷**。C8 要回答的正是前者。
void TraceStep(const char *label, double *previous) {
  if (getenv("SCOPE_STARTUP_TRACE") == nullptr) {
    return;
  }
  double now = SinceProcessStart();
  // 取不到進程啟動時間時印「—」，不印 0。0 會被讀成「這一段不用時間」，
  // 而真相是「量不到」—— 這是本專案反覆付出代價的一類錯誤。
  if (now <= 0.0) {
    fprintf(stdout, "[startup]   step %-20s      — ms\n", label);
    fflush(stdout);
    return;
  }
  fprintf(stdout, "[startup]   step %-20s %6.0f ms  (+%5.0f)\n",
          label, now, now - *previous);
  fflush(stdout);
  *previous = now;
}

/// 從已載入（或未載入）的 framework bundle 讀執行期版本。
NSString *FrameworkVersion() {
  NSString *frameworks = [[NSBundle mainBundle] privateFrameworksPath];
  if (frameworks.length == 0) {
    return @"unknown";
  }
  NSString *path = [frameworks
      stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
  NSBundle *bundle = [NSBundle bundleWithPath:path];
  // 變數不可以叫 short —— 它是 C++ 的型別關鍵字，在 .mm 裡會直接編不過。
  NSString *runtimeVersion =
      [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
  return runtimeVersion.length > 0 ? runtimeVersion : @"unknown";
}

}  // namespace

@implementation ScopeEngine

+ (BOOL)startWithCachePath:(NSString *)cachePath
                    locale:(nullable NSString *)locale {
  if (g_initialized) {
    return YES;
  }

  double step = SinceProcessStart();

  if (g_loader == nullptr) {
    g_loader = new CefScopedLibraryLoader();
    if (!g_loader->LoadInMain()) {
      NSLog(@"[Scope] 找不到 Chromium Embedded Framework。"
             "期望位置：Contents/Frameworks/Chromium Embedded Framework.framework");
      delete g_loader;
      g_loader = nullptr;
      return NO;
    }
    TraceStep("dlopen framework", &step);
  }

  if (g_logPath == nil) {
    g_logPath = [DefaultLogPath() copy];
  }

  BuildArgs();
  CefMainArgs mainArgs(static_cast<int>(g_argv.size()), g_argv.data());

  CefRefPtr<ScopeApp> app(new ScopeApp());

  // 主進程會拿到 -1；如果我們自己被當成子進程啟動（正常不會，因為 helper
  // 是獨立執行檔），這裡會阻塞到該進程結束並回傳它的 exit code。
  int exitCode = CefExecuteProcess(mainArgs, app, nullptr);
  if (exitCode >= 0) {
    exit(exitCode);
  }
  TraceStep("CefExecuteProcess", &step);

  CefSettings settings;
  // M1 明確不啟用 sandbox：ad-hoc 簽名 + sandbox 只會製造假 bug。
  // M5 做真正的簽名與公證時再開，屆時 helper 也要一起加 CefScopedSandboxContext。
  settings.no_sandbox = true;
  settings.log_severity = LOGSEVERITY_INFO;
  settings.multi_threaded_message_loop = false;
  settings.external_message_pump = false;

  CefString(&settings.log_file).FromString(g_logPath.UTF8String);
  CefString(&settings.root_cache_path).FromString(cachePath.UTF8String);
  CefString(&settings.cache_path).FromString(cachePath.UTF8String);
  CefString(&settings.accept_language_list)
      .FromString("zh-TW,zh;q=0.9,en;q=0.8");
  if (locale.length > 0) {
    CefString(&settings.locale).FromString(locale.UTF8String);
  }

  g_initialized = CefInitialize(mainArgs, settings, app, nullptr);
  TraceStep("CefInitialize", &step);
  return g_initialized;
}

+ (void)runMessageLoop {
  if (!g_initialized) {
    return;
  }
  CefRunMessageLoop();
}

+ (void)shutdown {
  if (!g_initialized) {
    return;
  }
  CefShutdown();
  g_initialized = false;
}

+ (BOOL)isRunning {
  return g_initialized;
}

+ (NSString *)versionString {
  return [NSString stringWithFormat:@"headers %@ · framework %@",
                                    @CEF_VERSION, FrameworkVersion()];
}

+ (NSString *)logPath {
  return g_logPath != nil ? g_logPath : DefaultLogPath();
}

+ (NSInteger)rendererTerminationCount {
  return (NSInteger)g_rendererTerminations.load();
}

@end
