// CEF 的 helper 進程啟動器。
//
// macOS 上 CEF 是多進程架構：browser（我們的 app 本體）、GPU、renderer、
// network utility 各自一個進程，而每一個都必須是一個 .app bundle ——
// 這是 Chromium 在 macOS 的硬性要求，不是 CEF 的設計選擇。
//
// 這支執行檔會被 build-app.sh 複製四次，分別命名為：
//   Scope Helper / Scope Helper (GPU) / Scope Helper (Renderer) / Scope Helper (Alerts)
// 名字不能改：CEF 用 `<CFBundleName> Helper<suffix>` 去找，寫死在
// cmake/cef_variables.cmake 的 CEF_HELPER_APP_SUFFIXES。
//
// 全部邏輯就三行：載入 framework、交給 CEF 判斷自己是哪種進程、然後阻塞。
// 不要在這裡加任何東西 —— helper 裡沒有 UI、沒有 Swift runtime、不該有邏輯。

#import <Foundation/Foundation.h>

#include <cstdio>
#include <cstdlib>

#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"

// 開發期追蹤：只要 /tmp/scope-trace-helpers 存在，就在 main 的第一行留痕。
//
// 這是為了回答一個只能靠證據回答的問題：CEF 到底有沒有真的把 helper exec 起來。
// 沒有痕跡 = exec 從未發生（路徑或命名不對）；有痕跡但之後死了 = 問題在
// framework 或參數。用檔案而不是環境變數，因為 CEF 啟動子進程時的環境
// 由 Chromium 決定，不能假設它會帶上我們的變數。M5 之前移除。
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
    // LoadInHelper 會往上三層找 framework：
    //   .../Contents/Frameworks/Scope Helper.app/Contents/MacOS/ →
    //   .../Contents/Frameworks/Chromium Embedded Framework.framework
    // 用 LoadInMain 會找死路（它只看自己的 Contents/Frameworks）。
    CefScopedLibraryLoader loader;
    if (!loader.LoadInHelper()) {
      fprintf(stderr,
              "ScopeHelper: 找不到 Chromium Embedded Framework，"
              "helper bundle 的位置可能不對\n");
      return 1;
    }

    CefMainArgs mainArgs(argc, argv);
    return CefExecuteProcess(mainArgs, nullptr, nullptr);
  }
}
