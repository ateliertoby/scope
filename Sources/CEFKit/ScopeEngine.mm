#import "ScopeCEF.h"
// 必須 import：提供 `extern "C"` 宣告，否則這裡的定義會用 C++ 名字修飾，Swift 連結失敗。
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

/// renderer 非正常結束的累計次數。不可放進匿名 namespace：`ScopeBrowserView.mm` 會 `extern` 它。
std::atomic<int> g_rendererTerminations{0};

const char *ScopeEngineVersion(void) { return CEF_VERSION; }

namespace {

/// 必須活到 process 結束：它持有 dlopen 的 handle，解構時會 dlclose。
CefScopedLibraryLoader *g_loader = nullptr;

/// `CefMainArgs` 只持有 `char **`，字串本體也要活著。
std::vector<std::string> g_argStorage;
std::vector<char *> g_argv;

bool g_initialized = false;
NSString *g_logPath = nil;

/// command line 開關集中在 `OnBeforeCommandLineProcessing`。
class ScopeApp : public CefApp {
public:
  void OnBeforeCommandLineProcessing(
      const CefString &process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    // 避免開發期被 keychain 授權彈窗卡住啟動。
    command_line->AppendSwitch("use-mock-keychain");

    (void)process_type;
  }

private:
  IMPLEMENT_REFCOUNTING(ScopeApp);
};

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

/// 自進程啟動（含 dyld）以來的毫秒數，原點與 Swift 的 `StartupTrace` 相同。取不到時回 0。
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

/// `SCOPE_STARTUP_TRACE` 開啟時，印出一段的累計與增量。
void TraceStep(const char *label, double *previous) {
  if (getenv("SCOPE_STARTUP_TRACE") == nullptr) {
    return;
  }
  double now = SinceProcessStart();
  // 取不到進程啟動時間時印「—」，避免被讀成 0 ms。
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

/// 從 framework bundle 的 Info.plist 讀執行期版本。
NSString *FrameworkVersion() {
  NSString *frameworks = [[NSBundle mainBundle] privateFrameworksPath];
  if (frameworks.length == 0) {
    return @"unknown";
  }
  NSString *path = [frameworks
      stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
  NSBundle *bundle = [NSBundle bundleWithPath:path];
  // 不可以叫 `short`：那是 C++ 關鍵字。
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

  // 主進程會拿到 -1；被當成子進程啟動時會阻塞到結束並回傳 exit code。
  int exitCode = CefExecuteProcess(mainArgs, app, nullptr);
  if (exitCode >= 0) {
    exit(exitCode);
  }
  TraceStep("CefExecuteProcess", &step);

  CefSettings settings;
  // ad-hoc 簽名下不啟用 sandbox；啟用時 helper 也要加 CefScopedSandboxContext。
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
