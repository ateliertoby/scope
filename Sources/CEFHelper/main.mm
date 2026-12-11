// CEF 的 helper 進程啟動器。build-app.sh 會把它複製成四個 .app：
// Scope Helper / Scope Helper (GPU) / Scope Helper (Renderer) / Scope Helper (Alerts)
// 名字不能改：CEF 用 `<CFBundleName> Helper<suffix>` 去找（CEF_HELPER_APP_SUFFIXES）。

#import <Foundation/Foundation.h>

#include <cstdio>
#include <cstdlib>

#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"

/// 定義在 `RendererBridge.mm`。
CefRefPtr<CefApp> ScopeCreateRendererApp();

// 開發期追蹤：/tmp/scope-trace-helpers 存在時記錄啟動參數，用來確認 CEF 有沒有真的 exec helper。
// 用檔案而不是環境變數：Chromium 不保證把環境變數傳給子進程。
static void TraceLaunch(int argc, char *argv[]) {
  if (access("/tmp/scope-trace-helpers", F_OK) != 0) {
    return;
  }
  FILE *file = fopen("/tmp/scope-helper-launch.log", "a");
  if (file == nullptr) {
    return;
  }
  fprintf(file, "pid=%d", getpid());
  for (int i = 0; i < argc; ++i) {
    fprintf(file, " %s", argv[i]);
  }
  fprintf(file, "\n");
  fclose(file);
}

int main(int argc, char *argv[]) {
  @autoreleasepool {
    TraceLaunch(argc, argv);
    // 必須用 LoadInHelper（往上三層找 framework）；LoadInMain 只看自己的 Contents/Frameworks。
    CefScopedLibraryLoader loader;
    if (!loader.LoadInHelper()) {
      fprintf(stderr,
              "ScopeHelper: 找不到 Chromium Embedded Framework，"
              "helper bundle 的位置可能不對\n");
      return 1;
    }

    CefMainArgs mainArgs(argc, argv);
    // 四個 helper 共用這支 binary，但 CEF 只在 renderer 進程呼叫 `GetRenderProcessHandler()`。
    CefRefPtr<CefApp> app = ScopeCreateRendererApp();
    return CefExecuteProcess(mainArgs, app, nullptr);
  }
}
