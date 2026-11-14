#!/bin/bash
#
# 回歸測試：把「修過的 bug」分成三層，每層用它能被驗證的方式驗。
#
#   L1 unit  純邏輯 + AppKit 結構（swift test）
#   L2 cef   CEF 生命週期 —— 單元測試碰不到，只能真的跑 app
#   L3 quit  正常結束路徑
#
# 為什麼要分層：`DoClose` 回傳值、`CreateBrowser` 在途、`CefInitialize` 時序
# 這三個 bug 全部無法在測試進程內重現（要有真的 renderer 子進程）。它們的
# 回歸測試只能是「跑一次真的 app，檢查它做了什麼」。反過來，responder chain
# 與選單狀態用真 app 驗太慢又不可靠，用單元測試就好。
#
# 用法：
#   ./scripts/regress.sh            # 全部
#   ./scripts/regress.sh unit       # 只跑 L1
#   ./scripts/regress.sh cef        # 只跑 L2/L3
#   ./scripts/regress.sh --build    # 先重建 .app 再跑
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
APP_BUNDLE="$ROOT/build/Scope.app"
OUT="/tmp/scope-regress"
mkdir -p "$OUT"

# C4 之後，app 啟動會讀／寫使用者的預設會話。診斷檯必須完全關掉它：
# 否則每一節都會「恢復」上一節留下的分頁，而所有假設「一開始只有一個分頁」
# 的斷言會連鎖失敗（加 C4 之後一次紅了 10 條，而產品是對的）。
# 2m 那一節自己用 SCOPE_SESSION_OFF=0 覆寫。
export SCOPE_SESSION_OFF=1
# 同理：休眠（M3 C3）預設關掉。其他節都會開一堆分頁再等，若休眠偷偷生效，
# 「renderer 數」「分頁標題」這些斷言會隨機紅，而產品是對的。
# 2q 那一節自己用 SCOPE_HIB_OFF=0 覆寫。
export SCOPE_HIB_OFF=1

PASS=0
FAIL=0
FAILED_NAMES=()

pass() { PASS=$((PASS + 1)); echo "  ✅ $1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  ❌ $1"; }

# 期望某個字串出現在檔案裡。
expect_contains() {
  local name="$1" file="$2" pattern="$3"
  if grep -qF -- "$pattern" "$file"; then
    pass "$name"
  else
    fail "${name}（找不到：${pattern}）"
  fi
}

# 期望某個字串**不**出現。
expect_absent() {
  local name="$1" file="$2" pattern="$3"
  if grep -qF -- "$pattern" "$file"; then
    fail "${name}（不應該出現：${pattern}）"
  else
    pass "$name"
  fi
}

expect_exit() {
  local name="$1" actual="$2" expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$name"
  else
    fail "${name}（exit=${actual}，期望 ${expected}）"
  fi
}

# 每次執行前都要清乾淨：Chromium 的 process singleton 會鎖住 user data dir，
# 舊實例還在跑的話新實例的 `CefInitialize` 會回 false，訊息是
# 「Opening in existing browser session.」—— 那會被誤讀成「引擎壞了」。
kill_scope() {
  pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
  # 等它真的消失，不要用固定 sleep 1。
  #
  # 2026-11-07（C6）：固定 sleep 在機器忙的時候不夠，舊進程還在，下一句
  # `open -a` 就把 URL 交給**那個舊實例**；而它是回歸用 `SCOPE_SESSION_OFF=1`
  # 直接開的，於是永遠不寫會話資料庫 —— 症狀是「app 沒有起來」，但 app
  # 其實活著（Apple Event 照樣收到）。八條斷言一起紅，而原因在上一段。
  local i=0
  while pgrep -f "Scope.app/Contents/MacOS/Scope" > /dev/null 2>&1 && [ "$i" -lt 50 ]; do
    sleep 0.2
    i=$((i + 1))
  done
  # Chromium 的 process singleton：被 SIGTERM 之後 `SingletonLock` 可能留在原地。
  # 留著的話下一次 `CefInitialize` 會直接回 false
  # （"Failed to create … SingletonLock: File exists … Aborting now"），
  # app 靜靜退回 StubSurface —— 於是所有 CEF 斷言變成毫無意義的 PASS。
  # 2026-11-01 實際踩過一次（C4 導航診斷整輪跑在 StubSurface 上）。
  rm -f "$HOME/Library/Caches/app.scope.browser/SingletonLock" \
        "$HOME/Library/Caches/app.scope.browser/SingletonSocket" \
        "$HOME/Library/Caches/app.scope.browser/SingletonCookie"
}

crash_count() {
  ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -c "^Scope-" || true
}

# 跑 app，並且確保它成為前台。
#
# 為什麼需要：由 shell 直接執行 bundle 內的 binary 時，macOS **不會**讓它
# 成為 frontmost，而 `NSApp.activate(ignoringOtherApps:)` 在 macOS 14+ 也
# 不足以搶走焦點。結果是 `NSApp.keyWindow == nil`，而 nil-target 的選單
# 動作要靠 key window 的 responder chain 找 target —— 全部找不到。
#
# 症狀與「responder chain 壞了」一模一樣：`⌘T handled=true` 但分頁數不變、
# `firstResponder=NSWindow`。我第一次跑就把它誤判成 regression，查了幾輪
# 才發現是 app 沒有 active。用 `open -a`（經 LaunchServices）才會激活。
#
# 用法：`SCOPE_SEND_KEYS=... run_app_activated "$log"`
run_app_activated() {
  local log="$1"
  "$APP" > "$log" 2>&1 &
  local pid=$!
  sleep 2
  if kill -0 "$pid" 2>/dev/null; then
    open -a "$APP_BUNDLE" 2>/dev/null
    sleep 1
  fi
  wait "$pid"
}

run_unit() {
  echo ""
  echo "== L1 · 單元與結構（swift test）=="
  local log="$OUT/unit.log"
  if swift test --disable-sandbox > "$log" 2>&1; then
    local count
    count="$(grep -o "Test run with [0-9]* tests passed" "$log" | head -1)"
    pass "swift test：$count"
  else
    fail "swift test 有失敗（見 ${log}）"
    grep -E "✘ Test .* recorded an issue" "$log" | head -8 | sed 's/^/       /'
  fi
}

run_cef() {
  echo ""
  echo "== L2 · CEF 生命週期（真的跑 app）=="

  if [[ ! -x "$APP" ]]; then
    fail "找不到 $APP —— 先跑 ./scripts/build-app.sh"
    return
  fi

  # --- 2a. ⌘T／⌘W：responder chain + 選單驗證 -------------------------
  #
  # 這一條鎖的是 2026-10-29 的 bug：動作放在 contentView，first responder
  # 變成 NSWindow 之後選單就找不到 target，⌘T／⌘W 全部「按了沒反應」。
  # 用 `performKeyEquivalent` 送合成鍵，不需要 Accessibility 權限。
  local keys_log="$OUT/keys.log" exit_code
  kill_scope
  rm -f "$keys_log"
  SCOPE_SEND_KEYS="t,w,w,w,t" SCOPE_QUIT_AFTER=14 run_app_activated "$keys_log"
  exit_code=$?

  echo "  （按鍵序列 t,w,w,w,t）"
  expect_contains "⌘T 開到 2 個分頁" "$keys_log" "⌘T handled=true 之後 分頁數=2"
  expect_contains "⌘W 關到 1 個分頁" "$keys_log" "⌘W handled=true 之後 分頁數=1"
  expect_contains "⌘W 關到 0 個分頁" "$keys_log" "⌘W handled=true 之後 分頁數=0"
  expect_contains "⌘W 在 0 個分頁時不再改變" "$keys_log" "⌘W handled=true 之後 分頁數=0"
  # 這一條接受「即時讀到 1」或「0.4 秒後讀到 1」。
  #
  # 為什麼放寬：新分頁的建立是同步的，但**報表的瞬間**偶爾會落在 CEF 完成
  # 建立之前（2026-11-04 實測 1/15 次）。只讀即時值就會偶爾紅，而紅的那次
  # 產品其實是對的 —— 一個偶爾誤報的斷言最後一定被忽略，比沒有更差。
  #
  # 放寬的邊界很窄：兩個讀數都是 0 仍然是**失敗**。那代表「沒有建立」或
  # 「建立了又被關掉」，兩者都是真 bug。
  if grep -qF -- "⌘T handled=true 之後 分頁數=1" "$keys_log" \
     || grep -qF -- "⌘T 稍後 分頁數=1" "$keys_log"; then
    pass "關光之後 ⌘T 仍然有效"
  else
    fail "關光之後 ⌘T 仍然有效（即時與稍後都是 0）"
    grep -F "⌘T" "$keys_log" | tail -3 | sed 's/^/      /'
  fi
  expect_exit "按鍵序列結束正常" "$exit_code" "0"

  # --- 2b. 關分頁的 teardown 路徑 --------------------------------------
  #
  # 鎖的是 2026-10-29 的另一個 bug：`DoClose` 回傳 false 會令 CEF 對
  # browser 的頂層父視窗發 performClose:，於是「關一個分頁」變成
  # 「關掉主視窗」→ app 自己退出。症狀是 app 消失但沒有 crash report。
  #
  # 判準有兩個，缺一不可：
  #   1. 進程活到最後（有印出「全程無 crash」）
  #   2. `OnBeforeClose` 真的被呼叫（回傳 true 之前，這個回呼從來沒來過）
  local churn_log="$OUT/churn.log"
  kill_scope
  rm -f "$churn_log"
  SCOPE_CEF_TRACE=1 SCOPE_CLOSE_TAB_AFTER=3 "$APP" > "$churn_log" 2>&1
  exit_code=$?

  echo "  （開一個分頁、關掉、再關掉最後一個）"
  expect_contains "關掉所有分頁後 app 仍存活" "$churn_log" "全程無 crash，最後分頁數 0"
  expect_exit "關分頁流程結束正常" "$exit_code" "0"

  local closes
  closes="$(grep -c "OnBeforeClose" "$churn_log" || true)"
  if [[ "$closes" -ge 2 ]]; then
    pass "OnBeforeClose 收到 $closes 次（兩個 browser 都真的關閉）"
  else
    fail "OnBeforeClose 只收到 $closes 次 —— browser 沒有真正關閉"
  fi
  expect_absent "關分頁不會觸發 terminate" "$churn_log" "terminate 被呼叫"

  # --- 2c. 在 browser 建立途中就關掉它（use-after-free 路徑）-------------
  #
  # 這是 2026-10-29 的第三個 bug：`CreateBrowser` 已送出但 `OnAfterCreated`
  # 未到時，CEF 手上還握著 client 指標。那時若拆掉 client，之後 CEF 回呼
  # `OnAfterCreated` 就是 use-after-free（實測未修時**退出碼 139**）。
  #
  # 2b 的場景等 1.5 秒才關，早就建立完成，踩不到這條路徑。所以要一個
  # 「幾乎立即關閉」的場景，並斷言真的走到了延後分支。
  local fast_log="$OUT/churn-fast.log"
  kill_scope
  rm -f "$fast_log"
  SCOPE_CEF_TRACE=1 SCOPE_CLOSE_TAB_AFTER=3 SCOPE_CHURN_GAP=0 "$APP" > "$fast_log" 2>&1
  exit_code=$?

  echo "  （開分頁後同一個 run loop turn 就關掉：建立途中的關閉路徑）"
  expect_exit "建立途中關閉不會 crash" "$exit_code" "0"
  expect_contains "走的是「延後到 OnAfterCreated」分支" "$fast_log" "建立中，延後到 OnAfterCreated"
  expect_contains "最終仍然關乾淨" "$fast_log" "全程無 crash"

  # --- 2d. 輸入：焦點、點擊、鍵盤、滾輪 ---------------------------------
  #
  # 鎖的是 C2 的核心：鍵盤焦點必須在 CEF 自己那層 view（`RenderWidgetHostViewCocoa`
  # 才是 NSTextInputClient）。交給外殼的容器，症狀是「打不到字，但完全不報錯」。
  #
  # 每一項都由 DOM 狀態斷言（`activeElement`、`textarea.value`、`scrollY`），
  # 不是「跑完沒報錯」。中文輸入法仍然只能人眼驗（合成事件沒有 marked text）。
  local input_log="$OUT/input.log"
  kill_scope
  rm -f "$input_log"
  SCOPE_TEST_PAGE=1 SCOPE_INPUT_TEST=4 run_app_activated "$input_log"
  exit_code=$?

  echo "  （測試頁 selftest.html：焦點、點擊、鍵盤、滾輪）"
  expect_exit "輸入診斷全部通過" "$exit_code" "0"
  expect_contains "焦點在 CEF 的內容 view" "$input_log" "PASS  焦點在 CEF 的內容 view 上"
  expect_contains "IME 前提（NSTextInputClient）" "$input_log" "PASS  first responder 支援 NSTextInputClient"
  expect_contains "IME 前提（NSTextInputClient）" "$input_log" "PASS  first responder 支援 NSTextInputClient"
  expect_contains "點擊命中 textarea" "$input_log" "點擊後 activeElement.id = ta"
  expect_contains "鍵盤輸入進到頁面" "$input_log" "textarea.value = \"ab\""
  expect_contains "滾輪令頁面捲動" "$input_log" "PASS  滾輪令頁面捲動"

  # --- 2e. 分頁切換之後，焦點有沒有跟著走 -------------------------------
  #
  # 這是 2026-10-31 發現的真 bug：切換分頁只換顯示，first responder 不會自動
  # 跟著換。實測舊 code 在 ⌘1 之後 firstResponder 變成 `ScopeBrowserView`
  # —— 使用者打字會打進一個看不見的地方。
  #
  # 只驗「單一分頁」抓不到：CEF 建立 browser 時會自己搶焦點，所以一個分頁
  # 的情況下舊 code 也會綠。一定要切換。
  local focus_log="$OUT/focus.log"
  kill_scope
  rm -f "$focus_log"
  SCOPE_FOCUS_SWITCH_TEST=2 run_app_activated "$focus_log"
  exit_code=$?

  echo "  （1 → 2 → 1 → 2 → 關 → 0 → 新開）"
  expect_exit "焦點切換測試結束正常" "$exit_code" "0"
  expect_absent "切換分頁後焦點沒有留在外殼" "$focus_log" "焦點在當前分頁內容=N"
  expect_contains "關到 0 個分頁" "$focus_log" "無分頁，焦點不適用"
  expect_contains "由 0 個分頁開新的仍拿到焦點" "$focus_log" "⌘T 由 0 個分頁開新的｜分頁=1 active=1"

  # --- 2f. 網址欄（⌘L）---------------------------------------------------
  #
  # 2026-11-01 加。這一天發現「開了一個 browser，但冇地方可以打字」——
  # 原計劃的 ⌘L 在 C4，提前做。這一條鎖住四件事：焦點進得了輸入框、
  # Enter 之後收起、`example.com` 會補成 https、焦點交回頁面。
  #
  # 只看 `currentURL`（`load()` 會立即設定），所以不需要網絡。
  local omni_log="$OUT/omnibox.log"
  kill_scope
  rm -f "$omni_log"
  SCOPE_OMNIBOX_TEST=2 run_app_activated "$omni_log"
  exit_code=$?

  echo "  （⌘L → 輸入 example.com → Enter）"
  expect_exit "網址欄流程通過" "$exit_code" "0"
  expect_contains "網址欄取得鍵盤焦點" "$omni_log" "PASS  焦點在網址欄（field editor）"
  expect_contains "example.com 補成 https" "$omni_log" "https://example.com"
  expect_contains "Enter 之後收起" "$omni_log" "PASS  Enter 之後網址欄收起"
  expect_contains "焦點交回頁面" "$omni_log" "PASS  焦點交回頁面"

  # --- 2g. 多分頁：切換不重載、關閉放掉 renderer、resize（C3）-----------
  #
  # 這一組全部由頁面狀態與進程數目斷言，不靠肉眼：
  #   - 切換不重載 → 頁面內的 JS 變數還在
  #   - renderer 真的死  → 進程數目（用 PROC_ALL_PIDS，不是 childpids：
  #     後者實測少報，10 個分頁只回 3 個）
  #   - resize 有跟隨   → document.clientWidth
  #
  # 用 4 個分頁而不是 10：診斷要跑 30 秒，而 4 個已經能驗到「數目隨開關增減」
  # 與「關閉後回到基準」這兩件事。10 個分頁的完整數據在
  # docs/plans/M1.md §5.8。
  local tabs_log="$OUT/tabs.log"
  kill_scope
  rm -f "$tabs_log"
  SCOPE_TABS_TEST=4 "$APP" > "$tabs_log" 2>&1
  exit_code=$?

  echo "  （開 4 個分頁 → 切換 → resize → 關一半 → 全關 → 再開一輪）"
  expect_exit "多分頁診斷全部通過" "$exit_code" "0"
  expect_contains "切換分頁不重載" "$tabs_log" "PASS  切換不重載（JS 變數仍在）"
  expect_contains "內容跟隨視窗 resize" "$tabs_log" "PASS  內容跟隨視窗 resize"
  expect_contains "隱藏中的分頁也 resize" "$tabs_log" "PASS  隱藏中的分頁也跟隨 resize"
  expect_contains "關掉一半後 renderer 減少" "$tabs_log" "PASS  關掉一半分頁後 renderer 減少"
  expect_contains "全關後 renderer 回到基準" "$tabs_log" "PASS  關閉後 renderer 進程回到基準"
  expect_contains "第二輪不累積 renderer" "$tabs_log" "PASS  重開一輪不會累積 renderer"
  expect_contains "背景分頁不燒 CPU" "$tabs_log" "PASS  背景分頁沒有持續燒 CPU"

  # --- 2h. 導航、選單狀態、命令面板（C4）--------------------------------
  #
  # 鎖三件事：
  #   1. 上一頁／下一頁要**導航之後**才亮（選單與命令面板用的是同一個狀態）
  #   2. 命令面板只列出「現在真的做得到」的命令
  #   3. 在面板打網址不可以是死路（舊版：打完一條結果都沒有）
  #
  # 歷史用兩個本機檔案頁製造（`newtab.html` → `selftest.html`），不碰網絡。
  # 第一行會先驗「引擎真的是 Chromium」：2026-11-01 踩過 SingletonLock 殘留，
  # 令 app 靜靜退回 StubSurface —— 整輪診斷照樣跑完、⌘1–9 照樣 PASS，
  # 但一個 CEF 斷言都沒有驗到。所以引擎不對就整個判失敗。
  local nav_log="$OUT/nav.log"
  kill_scope
  rm -f "$nav_log"
  SCOPE_NAV_TEST=2 run_app_activated "$nav_log"
  exit_code=$?

  echo "  （第二頁 → 上一頁 → 下一頁 → 面板：上一頁／打網址／命令字／新分頁 → ⌘3 ⌘9 ⌘1）"
  expect_exit "導航與命令面板診斷全部通過" "$exit_code" "0"
  expect_absent "引擎沒有退回 StubSurface" "$nav_log" "引擎沒有啟動"
  expect_absent "沒有任何 FAIL" "$nav_log" "  FAIL  "
  expect_contains "導航之後上一頁才亮起" "$nav_log" "PASS  導航到第二頁之後才出現歷史（canGoBack=true）"
  expect_contains "上一頁回到前一頁" "$nav_log" "PASS  上一頁回到第一頁"
  expect_contains "回到前一頁後下一頁亮起" "$nav_log" "PASS  回到第一頁後「下一頁」亮起來"
  expect_contains "面板列出「上一頁」" "$nav_log" "PASS  面板有「上一頁」"
  expect_contains "面板不列做不到的命令" "$nav_log" "PASS  面板沒有「下一頁」（沒有下一頁可去）"
  expect_contains "面板執行上一頁" "$nav_log" "PASS  面板執行「上一頁」真的回到第一頁"
  expect_contains "面板打網址有出路" "$nav_log" "PASS  打網址時第一條是「前往 …」"
  expect_contains "網址候選補上 https" "$nav_log" "PASS  候選的網址補上 https"
  expect_contains "命令字不被當成網址" "$nav_log" "PASS  命令字不會被當成網址"
  expect_contains "⌘3 切換分頁" "$nav_log" "PASS  ⌘3 切到第 3 個分頁"
  expect_contains "⌘9 切到最後一個分頁" "$nav_log" "PASS  ⌘9 切到第 5 個分頁"
  expect_contains "⌘1 切回第一個分頁" "$nav_log" "PASS  ⌘1 切到第 1 個分頁"
  # --- 2i. 觀測層：歸因、面板、匯出、隱私（C5）--------------------------
  #
  # 這一整條路只有在「真的跑過一次」才會壞，而壞掉時大部份情況不會報錯：
  #   歸因漏一個進程   → 排行失真，但總量仍然對得上自己
  #   匯出把 nil 寫成 0 → 「不知道」變成「沒在用」，兩者是相反結論
  #   消毒漏一條       → 帶 token 的網址進了要貼給人看的檔案
  #
  # 用 `scripts/observe.sh` 而不是在回歸裡再寫一次：它已經有 timeout、
  # 清 Singleton 鎖、以及「進程死了但沒有結論 = crash」的判斷。這裡只斷言
  # 它的結論，另外自己再讀一次那兩個報告檔（跨進程驗檔案契約）。
  local obs_log="$OUT/observability.log"
  local obs_reports="$OUT/reports"
  kill_scope
  rm -f "$obs_log"
  rm -rf "$obs_reports"
  mkdir -p "$obs_reports"
  # 觀測層的成本斷言（取樣 < 10ms／秒）在機器忙的時候會失真：
  # 2026-11-10 實測同一個 binary，load 5.36 時 12.7ms（紅）、load 3.63 時 2.8ms（綠）。
  # 那不是產品回歸，是「量測成本」這件事本身受負載影響。所以把當刻的負載印出來 ——
  # 下次紅的時候一眼看得出是產品還是機器，不用再花七分鐘重跑一次去分辨。
  echo "  （機器負載：$(uptime | sed 's/.*load averages: //')）"
  SCOPE_OBS_REPORT_DIR="$obs_reports" ./scripts/observe.sh "$obs_log" > /dev/null 2>&1
  exit_code=$?

  echo "  （5 個真站 → 取樣 → 面板：排序／3 次點擊 → 匯出 → 殺 renderer → 關分頁）"
  expect_exit "觀測層診斷全部通過" "$exit_code" "0"
  expect_absent "觀測層診斷沒有 FAIL" "$obs_log" "  FAIL  "
  expect_contains "診斷跑到結論" "$obs_log" "結果：PASS（M2 C0＋C1＋C2＋C3＋C4）"
  expect_contains "歸因總和 = renderer 總和" "$obs_log" "PASS  歸因總和 = renderer 總和"
  expect_contains "每個分頁都對到 renderer" "$obs_log" "PASS  每個 tab 都對到至少一個 pid"
  expect_contains "renderer 死後不是若無其事" "$obs_log" "PASS  殺掉 renderer 之後沒有若無其事（state=stale）"
  expect_contains "面板推窄內容區" "$obs_log" "PASS  內容區真的被推窄"
  expect_contains "3 次互動到單一來源" "$obs_log" "PASS  總共 3 次互動"
  expect_contains "面板更新成本有兩組樣本" "$obs_log" "PASS  兩組都有樣本"
  expect_contains "匯出不含個資" "$obs_log" "PASS  匯出：報告不含 query／fragment／本機路徑"

  # 檔案層：跨進程再驗一次契約（記憶體內的斷言看不到編碼與換行的問題）。
  if python3 - "$obs_reports/scope-c4-report.json" <<'PY'
import json, sys
try:
    document = json.load(open(sys.argv[1]))
except Exception as error:
    print(f"讀不到 JSON：{error}")
    sys.exit(1)
if document.get("schema") != "scope.observability/1":
    print(f"schema 不對：{document.get('schema')}")
    sys.exit(1)
if not document.get("tabs"):
    print("沒有分頁")
    sys.exit(1)
if not document["network"]["consistent"]:
    print("網路歸因不一致")
    sys.exit(1)
if not document["renderer"]["consistent"]:
    print("renderer 歸因不一致")
    sys.exit(1)
# nil 必須是 null，不可以是 0。
for tab in document["tabs"]:
    if tab["cpuPercent"] == 0 and tab["cpuSamples"] == 0:
        print(f"分頁 {tab['title']} 把「量不到」寫成 0")
        sys.exit(1)
slow = document.get("slowest") or []
if any("?" in (item.get("url") or "") for item in slow):
    print("報告裡有未消毒的網址")
    sys.exit(1)
sys.exit(0)
PY
  then
    pass "匯出 JSON 契約成立（schema／歸因／nil 不是 0／網址已消毒）"
  else
    fail "匯出 JSON 契約不成立"
  fi

  if grep -q "/Users/" "$obs_reports/scope-c4-report.md" 2>/dev/null; then
    fail "Markdown 報告含本機路徑"
  else
    pass "Markdown 報告不含本機路徑"
  fi

  # 對照組：`SCOPE_OBS_OFF=1` 必須真的關掉資料路徑。
  #
  # 沒有這一條，那個開關可能只是印一行字而仍然在取樣 —— 於是 C5 的 A/B
  # 兩邊都是「開」，量到 0 差距，而我會把它寫成「觀測層免費」。
  local obs_off_log="$OUT/observability-off.log"
  local obs_off_report="$OUT/observability-off.md"
  kill_scope
  rm -f "$obs_off_log" "$obs_off_report"
  SCOPE_OBS_OFF=1 SCOPE_VISIT_SITES="https://example.com" \
    SCOPE_EXPORT_REPORT="$obs_off_report" SCOPE_EXPORT_AFTER=6 SCOPE_EXPORT_QUIT=1 \
    "$APP" > "$obs_off_log" 2>&1
  exit_code=$?

  echo "  （SCOPE_OBS_OFF=1 → 匯出應該被拒絕，而不是匯出一份空殼）"
  expect_exit "關掉觀測層之後 app 正常退出" "$exit_code" "0"
  expect_contains "觀測層真的停用" "$obs_off_log" "觀測層已停用（SCOPE_OBS_OFF=1）"
  expect_contains "沒有樣本時匯出被拒絕" "$obs_off_log" "還沒有樣本，無法匯出"
  expect_absent "沒有寫出一份空殼報告" "$obs_off_log" "統計："
  if [[ -f "$obs_off_report" ]]; then
    fail "關掉觀測層之後仍然寫出了報告檔"
  else
    pass "關掉觀測層之後沒有產出報告檔"
  fi
  # --- 2j. 動作通道：新視窗連結、右鍵選單（M1.5 C1）--------------------
  #
  # C1 之前，點 `target="_blank"` 的連結是「按了沒有反應」：CEF 其實開了一個
  # 沒有網址欄的原生 popup 視窗，被主視窗蓋住。這一節是唯一能回到那個狀態的
  # 斷言。
  #
  # 兩件事只有在真 app 才驗得到：
  #   1. CEF 真的會叫 `OnBeforePopup`（決定寫對了但回呼沒接上，一樣沒反應）
  #   2. 滑鼠事件真的打到連結上（要經 LaunchServices 激活；視窗不是 key 時，
  #      點擊只會被當成「把視窗帶到前面」，網頁收到 0 次點擊）
  local popup_log="$OUT/popup.log"
  kill_scope
  rm -f "$popup_log"
  ( sleep 2; open -a "$APP_BUNDLE" 2>/dev/null ) &
  SCOPE_POPUP_TEST=4 SCOPE_POPUP_QUIT=1 "$APP" > "$popup_log" 2>&1
  expect_contains "空白處沒有連結項目" "$popup_log" "PASS  空白處：沒有自訂項目"
  expect_contains "選單命令開對網址" "$popup_log" "PASS  新分頁的網址就是右鍵那一條連結"
  expect_contains "target=_blank 開新分頁" "$popup_log" 'PASS  點 `target="_blank"` 連結開了一個新分頁'
  expect_contains "原分頁沒有被導航走" "$popup_log" "PASS  原本那一頁仍然在原網址"
  expect_contains "C1 診斷結論" "$popup_log" "結果：PASS"

  # --- 2k. 頁內搜尋（⌘F）（M1.5 C2）--------------------------------------
  #
  # 這一節驗的是「接線」而不是「演算法」：`Find()` 本身是一行呼叫，會錯的是
  #   - 焦點沒有落在輸入框（症狀：打了字，字跑到頁面）
  #   - 按「下一個」時沒有帶 `findNext: true`（症狀：永遠停在第一個）
  #   - `n/m` 沒有逐 tab（症狀：切 tab 之後見到別人的數字）
  # 三者都只有在真 CEF + 真視窗裡才看得到。
  local find_log="$OUT/find.log"
  kill_scope
  rm -f "$find_log"
  SCOPE_FIND_TEST=4 SCOPE_FIND_QUIT=1 "$APP" > "$find_log" 2>&1
  expect_contains "⌘F 搶焦點" "$find_log" "PASS  焦點在輸入框"
  expect_contains "打字進入 find 而非頁面" "$find_log" "PASS  打的字真的進了 find bar 的輸入框"
  expect_contains "即時 n/m" "$find_log" "PASS  即時搜尋顯示 1/17"
  expect_contains "Enter 下一個" "$find_log" "PASS  Enter 跳到 2/17"
  expect_contains "⇧Enter 上一個" "$find_log" "PASS  ⇧Enter 回到 1/17"
  expect_contains "上一個繞回最後" "$find_log" "PASS  在第一個再按上一個 → 繞到最後一個"
  expect_contains "找不到顯示 0/0" "$find_log" "PASS  找不到時顯示 0/0"
  expect_contains "逐 tab 狀態" "$find_log" "PASS  第二個分頁顯示自己的 1/3"
  expect_contains "切回分頁保留狀態" "$find_log" "PASS  切回有搜尋的分頁 → bar 仍然在"
  expect_contains "ESC 關閉" "$find_log" "PASS  ESC 關掉 find bar"
  expect_contains "焦點回到頁面" "$find_log" "PASS  焦點回到頁面"
  expect_contains "C2 診斷結論" "$find_log" "結果：PASS"

  # --- 2l. 下載（M1.5 C3）------------------------------------------------
  #
  # 這一節與其他節不同：它需要一個真的 HTTP 伺服器（`download-test.sh`
  # 會自己起一個，含一個慢速端點給「取消」用）。驗的是磁碟上的事實：
  # 檔案大小、同名後綴、取消後無殘骸。
  #
  # 注意：`download-test.sh` 會自己 kill／啟動 app，也會自己清理
  # Singleton，所以這裡不用 `kill_scope` 之外的準備。
  local download_log="$OUT/download.log"
  rm -f "$download_log"
  kill_scope
  "$ROOT/scripts/download-test.sh" > "$download_log" 2>&1
  expect_contains "下載：檔案大小等於 Content-Length" "$download_log" "PASS  第一個檔案大小 == Content-Length"
  expect_contains "下載：同名加 (1)" "$download_log" 'PASS  同名第二次拿到「big (1).bin」'
  expect_contains "下載：取消生效" "$download_log" "PASS  取消之後狀態是「已取消」"
  expect_contains "下載：取消後無殘骸" "$download_log" "PASS  取消之後沒有 .crdownload 殘骸"
  expect_contains "下載：主執行緒不卡" "$download_log" "下載期間主執行緒最大停頓 < 500ms"
  expect_contains "下載：獨立核對通過" "$download_log" "PASS  下載目錄沒有 .crdownload 殘骸"
  expect_contains "下載：總判定" "$download_log" "總判定：PASS"

  # --- 2m. 會話恢復（M1.5 C4）--------------------------------------------
  #
  # 這一節真的會 kill -9。分兩段：
  #   1. 同一進程往返（寫入 → 另一條連線讀回）—— 證明資料真的落到磁碟
  #   2. seed 5 個分頁 → kill -9 → 重開 —— 證明 crash 之後仍然記得
  #
  # 使用者的真實會話先備份再還原（第一段會用到預設路徑）；kill -9 那一段
  # 用 SCOPE_SESSION_PATH 指向暫存檔，避免測試影響日常使用的分頁。
  local session_dir="$OUT/session"
  rm -rf "$session_dir"
  mkdir -p "$session_dir"
  local real_db="$HOME/Library/Application Support/Scope/Default/session.db"
  local backup_dir="$OUT/session-backup"
  rm -rf "$backup_dir"
  mkdir -p "$backup_dir"
  local had_session=0
  if [ -f "$real_db" ]; then
    had_session=1
    cp "$real_db" "$backup_dir/session.db" 2>/dev/null
    [ -f "$real_db-wal" ] && cp "$real_db-wal" "$backup_dir/session.db-wal" 2>/dev/null
    [ -f "$real_db-shm" ] && cp "$real_db-shm" "$backup_dir/session.db-shm" 2>/dev/null
  fi

  # C6 的 v1 來源要**在**下面那個 roundtrip 之前抓：roundtrip 用的是真庫，
  # 而它一開啟就會把真庫遷移成 v2。抓晚了就只剩一個 v2 庫可以「遷移」，
  # 那一條測試會永遠綠（根本沒有東西要遷移）。
  local v1_db="$session_dir/real-v1.db"
  local v1_count=0
  local v1_urls=""
  local v1_source="synthetic"
  rm -f "$v1_db" "$v1_db-wal" "$v1_db-shm"
  if [ -f "$real_db" ] && [ "$(sqlite3 "$real_db" "select version from schema_version limit 1;" 2>/dev/null)" = "1" ]; then
    cp "$real_db" "$v1_db"
    [ -f "$real_db-wal" ] && cp "$real_db-wal" "$v1_db-wal" 2>/dev/null
    [ -f "$real_db-shm" ] && cp "$real_db-shm" "$v1_db-shm" 2>/dev/null
    v1_source="使用者的真實 v1 庫"
  fi
  if [ "$v1_source" = "synthetic" ]; then
    # 使用者機器上沒有 v1 庫（第一次跑，或者之前已經遷移過）：用 v1 當年的
    # DDL 造一個。這仍然是「真正的 v1」，只是分頁是假的 —— 而回歸會把這件事
    # 寫在日誌裡，不會假裝它是使用者的資料。
    sqlite3 "$v1_db" <<'SQL'
CREATE TABLE schema_version (version INTEGER NOT NULL);
INSERT INTO schema_version (version) VALUES (1);
CREATE TABLE session_tabs (
    position  INTEGER PRIMARY KEY,
    url       TEXT    NOT NULL,
    title     TEXT    NOT NULL,
    is_active INTEGER NOT NULL
);
CREATE TABLE session_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
INSERT INTO session_tabs VALUES (0, 'file:///tmp/scope-migrate-one.html', 'V1 One', 0);
INSERT INTO session_tabs VALUES (1, 'file:///tmp/scope-migrate-two.html', 'V1 Two', 1);
INSERT INTO session_tabs VALUES (2, 'file:///tmp/scope-migrate-three.html', 'V1 Three', 0);
INSERT INTO session_meta VALUES ('clean_exit', '1');
SQL
  fi
  v1_count="$(sqlite3 "$v1_db" "select count(*) from session_tabs;" 2>/dev/null)"
  v1_urls="$(sqlite3 "$v1_db" "select url from session_tabs order by position;" 2>/dev/null | paste -sd'|' -)"

  local roundtrip_log="$OUT/session-roundtrip.log"
  kill_scope
  SCOPE_SESSION_OFF=0 SCOPE_SESSION_TEST=3 SCOPE_SESSION_QUIT=1 "$APP" > "$roundtrip_log" 2>&1
  expect_contains "會話：資料庫在預設路徑" "$roundtrip_log" "PASS  資料庫在 ~/Library/Application Support/Scope/Default/session.db"
  expect_contains "會話：另一個連線讀得回" "$roundtrip_log" "PASS  讀回的網址次序與現在完全一樣"
  expect_contains "會話：只有一個 active" "$roundtrip_log" "PASS  只有一個 active"
  expect_contains "會話：計劃只載入一個" "$roundtrip_log" "PASS  計劃中只有 1 個要真的載入"
  # 這一條是整套 C4 唯一覆蓋「五秒自動寫入」的斷言。第一版的 Timer 根本
  # 沒有響，而所有其他斷言都靠明確 flush —— 全套照樣綠。
  expect_contains "會話：節流自己寫入（沒有呼叫 flush）" "$roundtrip_log" "PASS  不用指令：節流自己寫了一次"
  expect_contains "會話：自動寫入的內容是 5 個分頁" "$roundtrip_log" "PASS  磁碟上已經是 5 個分頁（靠自動寫入）"
  expect_contains "會話：自動寫入也帶位置" "$roundtrip_log" "PASS  自動寫入也帶住位置"
  expect_contains "會話：往返結論" "$roundtrip_log" "結果：PASS"

  # 還原使用者的會話（上面那一段用過預設路徑）。
  rm -f "$real_db" "$real_db-wal" "$real_db-shm"
  if [ "$had_session" = "1" ]; then
    cp "$backup_dir/session.db" "$real_db" 2>/dev/null
    [ -f "$backup_dir/session.db-wal" ] && cp "$backup_dir/session.db-wal" "$real_db-wal" 2>/dev/null
    [ -f "$backup_dir/session.db-shm" ] && cp "$backup_dir/session.db-shm" "$real_db-shm" 2>/dev/null
  fi

  local crash_db="$session_dir/session.db"
  local seed_log="$OUT/session-seed.log"
  local restore_log="$OUT/session-restore.log"
  rm -f "$seed_log" "$restore_log" "$crash_db" "$crash_db-wal" "$crash_db-shm"
  kill_scope
  # C6：第 3 個分頁用長頁，捲到 3000 才寫入 —— 這樣「重啟之後回到原位」
  # 驗的是資料庫那一欄，不是記憶體裡的物件。
  SCOPE_SESSION_OFF=0 SCOPE_SESSION_PATH="$crash_db" SCOPE_SESSION_SEED=5 \
    SCOPE_SESSION_TALL=1 SCOPE_SESSION_SEED_SCROLL=3000 "$APP" > "$seed_log" 2>&1 &
  local seed_pid=$!
  local tries=0
  while [ "$tries" -lt 80 ] && ! grep -q "SEED-DONE" "$seed_log" 2>/dev/null; do
    sleep 0.5
    tries=$((tries + 1))
  done
  if grep -q "SEED-DONE" "$seed_log" 2>/dev/null; then
    pass "會話：種子已寫入（${tries} 次輪詢）"
  else
    fail "會話：種子寫入超時"
  fi
  # 真的 crash：SIGKILL 不會走 applicationWillTerminate。
  kill -9 "$seed_pid" 2>/dev/null
  wait "$seed_pid" 2>/dev/null
  sleep 1
  # SIGKILL 之後 SingletonLock 一定會留下來，下一次 CefInitialize 會靜靜失敗。
  rm -f "$HOME/Library/Caches/app.scope.browser/SingletonLock" \
        "$HOME/Library/Caches/app.scope.browser/SingletonSocket" \
        "$HOME/Library/Caches/app.scope.browser/SingletonCookie"

  SCOPE_SESSION_OFF=0 SCOPE_SESSION_PATH="$crash_db" SCOPE_SESSION_RESTORE=2 SCOPE_SESSION_EXPECT=5 \
    SCOPE_SESSION_EXPECT_ACTIVE=2 SCOPE_SESSION_EXPECT_SCROLL=3000 \
    SCOPE_SESSION_QUIT=1 "$APP" > "$restore_log" 2>&1
  expect_contains "會話：crash 後 5 個分頁全部回來" "$restore_log" "PASS  分頁數 5（現在 5）"
  expect_contains "會話：active 位置正確" "$restore_log" "PASS  active 是第 2 個"
  expect_contains "會話：只有一個真引擎" "$restore_log" "PASS  只有 1 個分頁有真引擎（現在 1）"
  expect_contains "會話：其餘休眠" "$restore_log" "PASS  其餘 4 個休眠（現在 4）"
  expect_contains "會話：休眠分頁沒有偷開進程" "$restore_log" "PASS  renderer 少於分頁數"
  expect_contains "會話：種子捲到 3000" "$seed_log" "PASS  種子：捲到 3000"
  expect_contains "會話：重啟之後捲回 3000" "$restore_log" "PASS  恢復之後捲回 3000"
  expect_contains "會話：位置真的寫進了資料庫" "$restore_log" "PASS  資料庫裡也記住了同一個位置"
  expect_contains "會話：切過去才載入" "$restore_log" "PASS  切到休眠分頁之後它才有引擎"
  expect_contains "會話：hydrate 之後仍然是 1 個新引擎" "$restore_log" "PASS  真引擎變成 2 個（現在 2）"
  expect_contains "會話：恢復結論" "$restore_log" "結果：PASS"

  local seed_urls restore_urls
  seed_urls="$(grep -m1 '^SEED-URLS ' "$seed_log" 2>/dev/null | sed 's/^SEED-URLS //')"
  restore_urls="$(grep -m1 '^RESTORE-URLS ' "$restore_log" 2>/dev/null | sed 's/^RESTORE-URLS //')"
  if [ -n "$seed_urls" ] && [ "$seed_urls" = "$restore_urls" ]; then
    pass "會話：次序與網址完全一樣（5 個）"
  else
    fail "會話：次序與網址不同"
    echo "    seed:    ${seed_urls}"
    echo "    restore: ${restore_urls}"
  fi

  # 上面那個 restore 是經 `NSApp.terminate` 結束的 —— 即 ⌘Q 那條路。
  # 由外殼直接讀資料庫（不經我們的程式碼）：clean_exit 應該已經變成 1。
  local clean_exit
  clean_exit="$(sqlite3 "$crash_db" "select value from session_meta where key='clean_exit';" 2>/dev/null)"
  if [ "$clean_exit" = "1" ]; then
    pass "會話：正常退出寫下 clean_exit = 1"
  else
    fail "會話：正常退出沒有寫 clean_exit（現在 ${clean_exit}）"
  fi

  # 正常退出之後再開一次：一樣要恢復 5 個（「恢復上次窗口」那條）。
  local clean_log="$OUT/session-clean-restore.log"
  SCOPE_SESSION_OFF=0 SCOPE_SESSION_PATH="$crash_db" SCOPE_SESSION_RESTORE=2 SCOPE_SESSION_EXPECT=5 \
    SCOPE_SESSION_QUIT=1 "$APP" > "$clean_log" 2>&1
  expect_contains "會話：正常退出之後仍然恢復 5 個" "$clean_log" "PASS  分頁數 5（現在 5）"
  expect_contains "會話：正常退出恢復結論" "$clean_log" "結果：PASS"

  # C6：v1 → v2 的遷移。用**真的 v1 庫**（使用者的，或者 v1 當年的 DDL 造的）。
  #
  # 三件事一起驗，因為它們都會「看起來成功」：
  #   1. 掃描之後版本是 2（不是「開得起來就算」）
  #   2. 分頁數與網址完全沒變（`CREATE TABLE IF NOT EXISTS` 不會加欄位，
  #      但一個寫壞的 ALTER 可以令整個 load 失敗 —— 那時分頁數是 0）
  #   3. 舊行得到 scroll_y = 0（不是 NULL、也不是被夾住的什麼值）
  local migrate_log="$OUT/session-migrate.log"
  rm -f "$migrate_log"
  kill_scope
  SCOPE_SESSION_OFF=0 SCOPE_SESSION_PATH="$v1_db" SCOPE_SESSION_MIGRATE=2 \
    SCOPE_SESSION_EXPECT="$v1_count" SCOPE_SESSION_QUIT=1 "$APP" > "$migrate_log" 2>&1
  echo "    v1 來源：${v1_source}（${v1_count} 個分頁）" >> "$migrate_log"
  expect_contains "會話：開啟之後版本是 2" "$migrate_log" "PASS  遷移之後 schema 是 2"
  expect_contains "會話：遷移沒有錯誤" "$migrate_log" "PASS  開啟沒有錯誤"
  expect_contains "會話：分頁數不變" "$migrate_log" "PASS  分頁數 ${v1_count}"
  expect_contains "會話：舊行得到 scroll_y = 0" "$migrate_log" "PASS  v1 的每一行都得到 scroll_y = 0"
  expect_contains "會話：遷移前留下備份" "$migrate_log" "PASS  遷移之前留下了 v1 備份"
  expect_contains "會話：備份真的是 v1" "$migrate_log" "PASS  備份本身仍然是 v1"
  expect_contains "會話：遷移結論" "$migrate_log" "結果：PASS"

  # 由外殼核對（不經我們的程式碼）：版本與網址次序。
  local migrated_version migrated_urls
  migrated_version="$(sqlite3 "$v1_db" "select version from schema_version limit 1;" 2>/dev/null)"
  migrated_urls="$(sqlite3 "$v1_db" "select url from session_tabs order by position;" 2>/dev/null | paste -sd'|' -)"
  if [ "$migrated_version" = "2" ]; then
    pass "會話：外殼讀到版本 2"
  else
    fail "會話：外殼讀到版本 ${migrated_version:-空}"
  fi
  if [ -n "$v1_urls" ] && [ "$v1_urls" = "$migrated_urls" ]; then
    pass "會話：遷移之後網址與次序完全一樣"
  else
    fail "會話：遷移之後網址不同"
    echo "    before: ${v1_urls}"
    echo "    after:  ${migrated_urls}"
  fi
  if [ -f "${v1_db}.v1.bak" ]; then
    pass "會話：備份檔案在磁碟上"
  else
    fail "會話：找不到 ${v1_db}.v1.bak"
  fi

  # C6：版本比 2 新 → 拒絕，當作沒有會話，而且**不改動**那個檔案。
  local future_db="$session_dir/future.db"
  local future_log="$OUT/session-future.log"
  rm -f "$future_db" "$future_db-wal" "$future_db-shm" "$future_log"
  sqlite3 "$future_db" <<'SQL'
CREATE TABLE schema_version (version INTEGER NOT NULL);
INSERT INTO schema_version (version) VALUES (99);
CREATE TABLE session_tabs (
    position  INTEGER PRIMARY KEY,
    url       TEXT    NOT NULL,
    title     TEXT    NOT NULL,
    is_active INTEGER NOT NULL,
    scroll_y  REAL    NOT NULL DEFAULT 0
);
INSERT INTO session_tabs VALUES (0, 'file:///tmp/scope-future.html', 'Future', 1, 0);
CREATE TABLE session_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
SQL
  kill_scope
  SCOPE_SESSION_OFF=0 SCOPE_SESSION_PATH="$future_db" SCOPE_SESSION_TOOFUTURE=2 \
    SCOPE_SESSION_QUIT=1 "$APP" > "$future_log" 2>&1
  expect_contains "會話：版本太新會拒絕" "$future_log" "PASS  版本太新 → 拒絕開啟"
  expect_contains "會話：拒絕之後開一個新分頁" "$future_log" "PASS  當作沒有會話：只有一個新分頁"
  expect_contains "會話：拒絕時不改動檔案" "$future_log" "PASS  拒絕時沒有改動那個資料庫"
  expect_contains "會話：拒絕結論" "$future_log" "結果：PASS"
  local future_version
  future_version="$(sqlite3 "$future_db" "select version from schema_version limit 1;" 2>/dev/null)"
  if [ "$future_version" = "99" ]; then
    pass "會話：外殼讀到版本仍然是 99"
  else
    fail "會話：版本被改成 ${future_version:-空}（應該留在 99）"
  fi

  # --- 2n. 系統開啟網址（M1.5 C5）----------------------------------------
  #
  # 兩層，缺一不可：
  #   1. 模擬（SCOPE_OPENURL_TEST）：決策與接線（換掉空白分頁／開新分頁／
  #      忽略 javascript:／去重）。快、決定性，不需要外部程式配合。
  #   2. 真實（browser-test.sh）：真的 `open -a` → Apple Event → 分頁，
  #      再由外殼讀 sqlite 核對。這是唯一驗得到「Info.plist 的 scheme 宣告
  #      對不對、NSAppleEventManager 有沒有登記」的地方 —— 模擬測試永遠
  #      驗不到那兩件事，而那兩件事正是「預設瀏覽器」的全部。
  #
  # browser-test.sh 會暫時移走使用者的會話資料庫（trap EXIT 一定還原），
  # 也會重新登記 LaunchServices。
  local openurl_log="$OUT/openurl.log"
  rm -f "$openurl_log"
  kill_scope
  SCOPE_OPENURL_TEST=4 SCOPE_OPENURL_QUIT=1 "$APP" > "$openurl_log" 2>&1
  expect_contains "開網址：空白分頁被換掉" "$openurl_log" "PASS  唯一的空白分頁被換掉，沒有變成兩個"
  expect_contains "開網址：沒有留下 about:blank" "$openurl_log" "PASS  沒有留下 about:blank"
  expect_contains "開網址：第二個開新分頁" "$openurl_log" "PASS  第二個網址開新分頁"
  expect_contains "開網址：第一個沒有被覆蓋" "$openurl_log" "PASS  第一個分頁沒有被覆蓋"
  expect_contains "開網址：一次兩個只第一個取焦點" "$openurl_log" "PASS  只有第一個取得焦點"
  expect_contains "開網址：javascript: 被忽略" "$openurl_log" "PASS  javascript: 被忽略，沒有開分頁"
  expect_contains "開網址：重複網址只開一個" "$openurl_log" "PASS  重複的網址只開一個分頁"
  expect_contains "開網址：診斷結論" "$openurl_log" "結果：PASS"

  local browser_log="$OUT/browser-test.log"
  rm -f "$browser_log"
  kill_scope
  if "$ROOT/scripts/browser-test.sh" > "$browser_log" 2>&1; then
    pass "開網址：真實 Apple Event 全部通過"
  else
    fail "開網址：browser-test.sh 失敗（見 ${browser_log}）"
    tail -12 "$browser_log" | sed 's/^/    /'
  fi
  expect_contains "開網址：冷啟動只有一個分頁" "$browser_log" "PASS  只有一個分頁（沒有先開一個空白頁）"
  expect_contains "開網址：暖啟動開新分頁" "$browser_log" "PASS  多了一個分頁"
  expect_contains "開網址：系統列為 http 處理程式" "$browser_log" "PASS  系統把 Scope 列為 http 的處理程式"
  expect_contains "開網址：總判定" "$browser_log" "總判定：PASS"

  # --- 2o. 拖放（M1.5 C6）------------------------------------------------
  #
  # 三層，分別驗不同的東西：
  #   1. 引擎那一層（檔案／網址拖到頁面）：**不是我們的程式碼**。驗的是
  #      Chromium 的 `WebContentsViewCocoa` 在、而且登記了那些型別，加上
  #      「我們沒有在容器上登記同樣的型別把它偷走」。
  #   2. 分頁列（外部網址／檔案 → 開分頁）：我們的程式碼，用假
  #      `NSDraggingInfo` 逐條驗，包括兩個拒絕。
  #   3. 拖出成新視窗：真的開視窗，含三個對照（視窗內、取消、會話主人）。
  #
  # 真拖放（有人真的按住滑鼠拖）**沒有**自動化 —— 環境沒有方法合成一個
  # 跨行程的拖曳。這一條要人手做，見 M1.5 §8 C6 的「沒做的事」。
  local drag_log="$OUT/drag.log"
  rm -f "$drag_log"
  kill_scope
  SCOPE_DRAG_TEST=4 SCOPE_DRAG_QUIT=1 "$APP" > "$drag_log" 2>&1
  expect_contains "拖放：分頁列接受外部型別" "$drag_log" "PASS  分頁列登記了 url／file-url／純文字"
  expect_contains "拖放：容器不與引擎搶 drop" "$drag_log" "PASS  內容容器沒有登記任何拖放型別"
  expect_contains "拖放：引擎自己接檔案與網址" "$drag_log" "PASS  引擎自己接了檔案與網址的拖放"
  expect_contains "拖放：網址開分頁" "$drag_log" "PASS  第二條網址：多了一個分頁"
  expect_contains "拖放：唯一空白分頁被換掉" "$drag_log" "PASS  外部網址：唯一的空白分頁被換掉"
  expect_contains "拖放：javascript: 被拒絕" "$drag_log" "PASS  javascript: 被拒絕"
  expect_contains "拖放：普通文字被拒絕" "$drag_log" "PASS  普通文字被拒絕"
  expect_contains "拖放：像網址的文字補 https" "$drag_log" "PASS  像網址的文字補上了 https"
  expect_contains "拖放：檔案開分頁" "$drag_log" "PASS  檔案：分頁是那個 file:// 網址"
  expect_contains "拖放：視窗內放手不開新視窗" "$drag_log" "PASS  對照：放手在視窗內不會開新視窗"
  expect_contains "拖放：取消不開新視窗" "$drag_log" "PASS  對照：取消拖曳不會開新視窗"
  expect_contains "拖放：拖出成新視窗" "$drag_log" "PASS  拖出：多了一個視窗"
  expect_contains "拖放：原分頁關閉" "$drag_log" "PASS  拖出：原本那個分頁已經關掉"
  expect_contains "拖放：新視窗沒有歷史（選項 A）" "$drag_log" "PASS  拖出：新分頁沒有上一頁"
  expect_contains "拖放：新視窗不寫會話" "$drag_log" "PASS  拖出：新視窗不是會話的主人"
  # 最後一個分頁被拖走：primary 關窗，Dock 再按一下要補回一個分頁。
  # 沒有這三條，「活著但沒有視窗、也沒有選單可以救」的狀態只能靠人手發現。
  expect_contains "拖放：最後一個分頁拖出成新視窗" "$drag_log" "PASS  最後一個分頁：判定是「新視窗」"
  expect_contains "拖放：primary 的視窗關掉" "$drag_log" "PASS  最後一個分頁：primary 的視窗已關"
  expect_contains "拖放：Dock 再開補回分頁" "$drag_log" "PASS  Dock 再開：primary 補回一個分頁"
  expect_contains "拖放：診斷結論" "$drag_log" "結果：PASS"

  # ---------------------------------------------------------------- C7 ----
  #
  # 服務（Services）與分享。兩層：
  #   1. 宣告層：`Info.plist` 的 `NSServices`、`NSPortName` 與 bundle 名一致、
  #      `NSMessage` 與實作的 selector 一致。這三件事任一錯了，服務會
  #      **出現在別的 app 的選單裡、按下去毫無反應** —— 症狀沒有 log。
  #   2. 行為層：用真的 `NSPasteboard` 餵文字／NSURL／垃圾給同一個處理函式。
  # 分享那一條的「選單真的畫在螢幕上」用 CGWindowList 量（layer≠0）。
  # 真服務（TextEdit → 右鍵 → 服務）要人手，見 M1.5 §8 C7。
  local share_log="$OUT/share.log"
  rm -f "$share_log"
  kill_scope
  # 這 3.5 秒不是保險，是量到的：分享診斷會在選單仍在追蹤時結束進程，
  # 而**連續快速啟動**新實例會令新實例的選單拿不到 window server 的視窗
  # （`popUp` 仍然阻塞 = 追蹤中，但 CGWindowList 6 秒內都是 0 個）。
  # 實測：間隔 0 秒 → 3 次只有 1 次量到；間隔 3 秒 → 2/2；間隔 10 秒 → 3/3。
  # 真人不會每 3 秒開一次瀏覽器，所以這是測試節奏造成的，不是產品行為。
  sleep 3.5
  SCOPE_SHARE_TEST=4 SCOPE_SHARE_QUIT=1 "$APP" > "$share_log" 2>&1
  expect_contains "服務：宣告了 1 條" "$share_log" "PASS  Info.plist 宣告了 1 條服務"
  expect_contains "服務：NSMessage 一致" "$share_log" "PASS  NSMessage 是 openURLFromService"
  expect_contains "服務：NSPortName 等於 bundle 名" "$share_log" "PASS  NSPortName 等於 CFBundleName"
  expect_contains "服務：App 選單裡有服務子選單" "$share_log" "PASS  那個項目的子選單就是 NSApp.servicesMenu"
  expect_contains "服務：responder chain 找得到" "$share_log" "PASS  responder chain 找得到 openURLFromService"
  expect_contains "服務：純文字網址被接受" "$share_log" "PASS  純文字網址：換掉了那一個空白分頁"
  expect_contains "服務：NSURL 開新分頁" "$share_log" "PASS  NSURL：開了一個新分頁"
  expect_contains "服務：javascript: 被拒絕" "$share_log" "PASS  javascript: 被拒絕"
  expect_contains "服務：普通文字被拒絕" "$share_log" "PASS  普通文字被拒絕"
  expect_contains "服務：多行開多個分頁" "$share_log" "PASS  兩行網址：開了兩個分頁"
  expect_contains "服務：最多 20 個分頁" "$share_log" "PASS  25 條網址：只開上限 20 個"
  expect_contains "服務：檔案網址可以開" "$share_log" "PASS  檔案網址：新分頁是那個檔案"
  expect_contains "服務：網址＋標題只開一個" "$share_log" "PASS  網址＋標題同時存在：只開一個分頁"
  expect_contains "分享：第一項是拷貝連結" "$share_log" "PASS  分享：第一項是「拷貝連結」"
  expect_contains "分享：有系統服務" "$share_log" "PASS  分享：系統提供了"
  expect_contains "分享：拷貝連結真的可用" "$share_log" "PASS  分享：拷貝連結寫進 pasteboard"
  expect_contains "分享：沒有標題的頁照樣可以分享" "$share_log" "PASS  無標題頁：選單照樣有"
  # 「選單有沒有進入追蹤迴圈」是硬斷言：`popUp` 會阻塞到選單關閉，所以
  # 「1.5 秒後仍未返回」就是「選單開了而且開著」，不受 window server 與負載影響。
  #
  # 「選單視窗有沒有出現在螢幕上」這一條**不再斷言**：2026-11-12 實測它受
  # 環境影響（連續快速啟動實例時，追蹤中但 6 秒內量到 0 個視窗；
  # 間隔 0 秒 1/3、3 秒 2/2、10 秒 3/3）。量到會印 PASS、量不到印「注意」，
  # 兩者都不影響結果 —— 詳細理由見 docs/plans/M3.md C2 發現 8。
  expect_contains "分享：選單進入追蹤迴圈" "$share_log" "PASS  分享：選單進入了追蹤迴圈"
  expect_contains "分享：診斷結論" "$share_log" "結果：PASS（"

  # ----------------------------------------------------------------- C8 ---
  #
  # 啟動時間的分段 trace 本身是一把量尺。一支量尺被靜靜拆掉，比數字變差更難發現
  # —— 「引擎 850ms」與「引擎 850ms（dlopen 40 + init 100 + dyld 700）」是
  # 兩個完全不同的結論（C8 就是靠它分清「我們的 handler 拖慢」與「機器磁碟冷」）。
  #
  # 這裡只斷言「量尺還在」與「它會講話」，**不**斷言 900ms 預算：
  # 回歸機器忙的時候，5 次取樣可能出現一次超過 900ms，那會令回歸本身不穩，
  # 而預算判定是 C8 手動量測的事（結果寫在 M1.5 §8）。
  local startup_log="$OUT/startup.log"
  rm -f "$startup_log"
  kill_scope
  SCOPE_STARTUP_TRACE=1 SCOPE_QUIT_AFTER=4 "$APP" > "$startup_log" 2>&1
  expect_contains "啟動：dlopen 分段" "$startup_log" "step dlopen framework"
  expect_contains "啟動：CefExecuteProcess 分段" "$startup_log" "step CefExecuteProcess"
  expect_contains "啟動：CefInitialize 分段" "$startup_log" "step CefInitialize"
  expect_contains "啟動：首頁里程碑" "$startup_log" "首頁載入完成"
  # 量測協定（預熱一次不計入）也要鎖住，否則「前兩次受編譯污染」會再發生一次。
  # 直接 grep 腳本本體，不要 `cat` 成變數：`grep -F` 對多行 pattern 是「任何一行
  # 匹配就算中」，那會令這一條在協定被改壞之後仍然綠。
  expect_contains "啟動：量測腳本有預熱步" "$ROOT/scripts/startup.sh" "預熱，不計入"

  # ------------------------------------------------- 2p. 快照儲存（M3 C2）---
  #
  # 快照儲存。這一節驗的是**像素往返**（截圖 → 裁切 → PNG → 解碼 → 讀像素），
  # 而「拿到一張圖」這件事本身不足以證明任何東西：C0 實測 `NSView.cacheDisplay`
  # 與 `CALayer.render` 在真實頁面上拿到一張**白紙**，而且在純色頁上完全正確。
  # 所以斷言用的是「中心像素是不是那個顏色」與「顏色種類夠不夠多」。
  #
  # `SCOPE_HIB_DIR` 指向暫存目錄：這一節會寫檔、刪檔、故意做壞檔，
  # 不可以跑在使用者真正的快照目錄裡。
  local snap_log="$OUT/snapshot.log"
  rm -f "$snap_log"
  kill_scope
  rm -rf "$OUT/hib-snapshots"
  SCOPE_HIB_DIR="$OUT/hib-snapshots" SCOPE_SNAPSHOT_TEST=3 SCOPE_SNAPSHOT_QUIT=1 \
    "$APP" > "$snap_log" 2>&1
  expect_contains "快照：截圖裁到內容區" "$snap_log" "PASS  紅頁：截圖裁到內容區（現在 2360×1392"
  expect_contains "快照：PNG 往返顏色不變" "$snap_log" "PASS  紅頁：PNG 往返之後中心仍然是 rgb(255, 0, 0)"
  expect_contains "快照：對照頁是另一個顏色" "$snap_log" "PASS  藍頁（對照）：PNG 往返之後中心仍然是 rgb(0, 0, 255)"
  expect_contains "快照：真實內容不是白紙" "$snap_log" "PASS  內容頁：截到真正的內容"
  expect_contains "快照：超過 3MB 會縮" "$snap_log" "PASS  雜訊頁：超過上限 → 有縮"
  expect_contains "快照：縮完 ≤ 3MB" "$snap_log" "PASS  雜訊頁：縮完之後 ≤ 3MB"
  expect_contains "快照：縮完仍然有內容" "$snap_log" "PASS  雜訊頁：縮細之後仍然有內容"
  expect_contains "快照：真實網頁在預算內" "$snap_log" "PASS  真實網頁：PNG 在 3MB 以內"
  expect_contains "快照：缺檔回 nil" "$snap_log" "PASS  不存在的檔：read 回 nil"
  expect_contains "快照：截斷的 PNG 回 nil" "$snap_log" "PASS  截斷的 PNG：read 回 nil"
  expect_contains "快照：垃圾內容回 nil" "$snap_log" "PASS  垃圾內容：read 回 nil"
  expect_contains "快照：刪檔之後回 nil" "$snap_log" "PASS  刪檔之後：read 回 nil"
  expect_contains "快照：關分頁會刪自己的快照" "$snap_log" "PASS  關分頁：被關那個的快照已刪"
  expect_contains "快照：不誤刪別人的快照" "$snap_log" "PASS  關分頁：另一個分頁的快照沒有被誤刪"
  expect_contains "快照：診斷結論" "$snap_log" "結果：PASS（21 條）"

  # ---------------------------------- 2q. 休眠、還原、守衛（M3 C3–C5）-------
  #
  # 休眠動作。這一節全部是「只有真機答得出」的問題：
  #   1. 兩個分頁休眠之後 renderer 真的走了嗎（集合不相交，不是數量下降 ——
  #      CEF 會留一個 spare，數量比不出死的是不是同一個）
  #   2. 主執行緒有沒有卡住（50ms 心跳的最大間隔，同時斷言心跳真的跑了）
  #   3. 佇列是不是一次只有一個
  #   4. 快照截到的是**離開那一刻那一頁**（紅頁 vs 藍頁兩個顏色）
  #
  # 第 4 條是這一節最容易被當成「有圖就好」的一條：休眠的對象是背景分頁，
  # 而截圖截的是視窗 —— 在休眠那一刻才截，會截到前台那一頁。
  # `hibernate-test.sh` 起兩個本地伺服器（不同 port ＝ 不同來源），否則
  # 同源的 file:// 分頁會共用一個 renderer，「下降 ≥ 2」量不到。
  #
  # 這一節的形狀（C7）：`hibernate-test.sh` 跑**四個階段、四次啟動**，每個
  # 階段自己印「結果：PASS（N 條）」；外殼再獨立重數一次 `PASS` 行、對退出
  # 碼、對期望條數，最後才寫總判定。下面先 grep 逐條行為，最後再驗總表
  # 有沒有跑完 —— 兩層問的是不同的問題（「這個行為有沒有發生」vs「整個台
  # 有沒有跑完」），只驗前者會讓一份提早結束的診斷看起來全綠。
  local hib_log="$OUT/hibernate.log"
  rm -f "$hib_log"
  kill_scope
  if "$ROOT/scripts/hibernate-test.sh" > "$hib_log" 2>&1; then
    pass "休眠：診斷全部通過"
  else
    fail "休眠：hibernate-test.sh 失敗（見 ${hib_log}）"
    grep -E "FAIL " "$hib_log" | head -8 | sed 's/^/    /'
  fi
  expect_contains "休眠：快照是離開那一刻的那一頁（紅）" "$hib_log" \
    "PASS  快照：紅頁離開前台時截到紅色"
  expect_contains "休眠：快照是離開那一刻的那一頁（藍）" "$hib_log" \
    "PASS  快照：藍頁離開前台時截到藍色"
  expect_contains "休眠：find bar 開著不休眠" "$hib_log" \
    "PASS  守衛：find bar 開著的分頁沒有被休眠"
  expect_contains "休眠：find bar 的理由" "$hib_log" \
    "PASS  守衛：理由就是 findBar"
  expect_contains "休眠：find bar 關掉之後休眠（對照）" "$hib_log" \
    "PASS  守衛對照：find bar 關掉之後，藍頁休眠了"
  expect_contains "休眠：下載中不休眠" "$hib_log" \
    "PASS  守衛：下載中的分頁沒有被休眠"
  expect_contains "休眠：下載結束之後休眠（對照）" "$hib_log" \
    "PASS  守衛對照：下載結束之後，背景分頁休眠了"
  expect_contains "休眠：冇快照照樣休眠（降級）" "$hib_log" \
    "PASS  降級：冇快照的分頁仍然休眠，用文字卡片"
  expect_contains "休眠：三個分頁三個 renderer（前提）" "$hib_log" \
    "PASS  預算：3 個分頁有 3 個不同的 renderer"
  expect_contains "休眠：那兩個分頁的 renderer 全部消失" "$hib_log" \
    "PASS  預算：休眠那兩個分頁的 renderer 全部消失"
  expect_contains "休眠：renderer 數下降 ≥ 2" "$hib_log" \
    "PASS  預算：renderer 數下降 ≥ 2"
  expect_contains "休眠：footprint 下降 > 32MB" "$hib_log" \
    "PASS  預算：總 footprint 下降 > 32MB"
  expect_contains "休眠：主執行緒停頓 < 100ms" "$hib_log" \
    "PASS  停頓：單次休眠主執行緒最大停頓 < 100ms"
  expect_contains "休眠：一次只有一個" "$hib_log" \
    "PASS  佇列：同時最多一個"
  expect_contains "休眠：OnBeforeClose 3 秒內回來" "$hib_log" \
    "PASS  關閉：OnBeforeClose 在 3 秒內回來"
  expect_contains "休眠：快照 PNG 真的在磁碟上" "$hib_log" \
    "PASS  快照：Hib B 的 PNG 在磁碟上"
  expect_contains "休眠：診斷結論" "$hib_log" "結果：PASS"

  # ------------------------------------------------------ 2q · C4 還原 ------
  #
  # 還原。這一節驗的是「切回去之後，見到的是甚麼、在哪個位置」：
  #   1. 切換那一刻畫面上是 snapshot（而引擎在它下面建立）—— 次序，不是感覺
  #   2. 捲動位置回到原位（用 DOM 讀回，不是「我們有叫過 scrollTo」）
  #   3. 還原之後沒有上一頁（D9 的結構性事實，鎖住它）
  #   4. 10 次的中位數與最大值（預算 300ms／500ms）
  #
  # 第 1 條要在**同一輪 runloop**斷言：等一秒再驗就變成「驗一個可能已經
  # 換過去的狀態」。第 2 條的重點是讀回 —— `scrollTo` 沒有回傳值，
  # 「送出去了」與「捲到了」是兩件事（C4 實測：第一下會被引擎丟掉）。
  expect_contains "還原：休眠時記住了捲動位置" "$hib_log" \
    "PASS  還原：休眠時記住了捲動位置"
  expect_contains "還原：snapshot 在切換的同一輪已掛上" "$hib_log" \
    "PASS  還原 #1：snapshot 那一層在切換的同一輪 runloop 已掛上"
  expect_contains "還原：那一刻引擎還未建" "$hib_log" \
    "PASS  還原 #1：那一刻只有「見到 snapshot」，引擎還未建"
  expect_contains "還原：那一層是有圖的 snapshot" "$hib_log" \
    "PASS  還原 #10：那一層是 **有圖** 的 snapshot"
  expect_contains "還原：完成之後收起 snapshot" "$hib_log" \
    "PASS  還原 #10：完成之後 snapshot 那一層收起了"
  expect_contains "還原：次序正確" "$hib_log" \
    "PASS  還原 #10：次序正確（snapshotShown>engineCreated>loadStarted>loadFinished>scrollApplied>engineShown）"
  expect_contains "還原：捲動回到 3000" "$hib_log" \
    "PASS  還原 #10：捲動回到 3000"
  expect_contains "還原：沒有上一頁（D9）" "$hib_log" \
    "PASS  還原 #10：沒有上一頁 —— D9 的結構性事實"
  expect_contains "還原：10 次樣本" "$hib_log" \
    "PASS  還原：10 次樣本（現在 10）"
  expect_contains "還原：中位數 < 300ms" "$hib_log" \
    "PASS  還原：中位數 < 300ms"
  expect_contains "還原：最大 < 500ms" "$hib_log" \
    "PASS  還原：最大 < 500ms"
  expect_contains "還原：診斷結論" "$hib_log" "結果：PASS"

  # ------------------------------------------------ 2q · C5 七個守衛 ------
  #
  # 七個守衛。每一條都有兩半：**原因就是它**（`keepReason == 它`）與
  # **它放手之後真的會休眠**。只有前半的話，一個「永遠不休眠」的實作會全綠；
  # 只有後半的話，一個「永遠休眠」的實作也會全綠。
  #
  # 這一組全部在 `scripts/hibernate-test.sh` 的第三輪（`guards2`）—— 它要
  # POST、要 12 秒的慢頁、要一個真的在播的影片，任何一項與前兩輪混在一起
  # 都會互相干擾。
  for guard_case in \
    "有影片在播|playingMedia|影片暫停之後" \
    "表單打了字未提交|unsubmittedForm|清空之後" \
    "下載中|activeDownload|下載結束之後" \
    "find bar 開著|findBar|find bar 關掉之後" \
    "頁面仍在載入|loading|慢頁載入完成之後" \
    "POST 結果頁|postResultPage|改用 GET 之後" \
    "JS 對話盒開著|jsDialog|對話盒按掉之後"
  do
    local label="${guard_case%%|*}"
    local rest="${guard_case#*|}"
    local guard_name="${rest%%|*}"
    local control="${rest#*|}"
    expect_contains "守衛(${guard_name})：${label} 擋住" "$hib_log" \
      "PASS  守衛：${label} —— 理由就是 ${guard_name}"
    expect_contains "守衛(${guard_name})：對照「${control}」會休眠" "$hib_log" \
      "PASS  守衛對照：${control} → 背景分頁休眠了"
  done
  # 前提：每一段的「我以為的狀態」都要真的成立，否則上面 14 條可以在
  # 一個完全不同的情況下通過。
  expect_contains "守衛：影片真的在播（前提）" "$hib_log" \
    "PASS  前提：canvas 串流真的在播"
  expect_contains "守衛：表單監聽器在載入時裝上（前提）" "$hib_log" \
    "PASS  前提：表單監聽器已經裝上"
  expect_contains "守衛：真的打到字（前提）" "$hib_log" \
    "PASS  前提：真的打到字"
  expect_contains "守衛：POST 結果頁真的是 POST（前提）" "$hib_log" \
    "PASS  前提：這一頁真的是 POST 的結果"
  expect_contains "守衛：對話盒真的彈出來（前提）" "$hib_log" \
    "PASS  前提：alert 的對話盒真的彈出來了"
  expect_contains "守衛：探測沒有卡住" "$hib_log" \
    "PASS  守衛：探測沒有整體逾時過"

  # ------------------------------------------------ 2q · 診斷台的總表（C7）---
  #
  # 上面每一條問的是「某個行為有沒有發生」。這一組問的是另一個問題：
  # **整個台有沒有跑完**。
  #
  # 為甚麼要分開問：`SCOPE_HIB_TEST` 之前每個階段只印「結果：PASS」而不印
  # 條數，於是「跑到第 3 條就停」與「109 條全綠」在 log 上長得一模一樣。
  # 一份提早結束的診斷會看起來完全正常 —— 這與 C4 那次「診斷階段並行跑，
  # 兩個斷言從來沒有執行過，整個 suite 仍然 PASS」是同一個形狀。
  #
  # 這裡只驗「總表真的寫了」與「它說的是 PASS」；條數的對帳（宣稱 vs 實際
  # vs 期望）在 `hibernate-test.sh` 裡面做，因為那裡才拿得到原始 log。
  for stage in guards budget wake guards2; do
    expect_contains "休眠：總表 ${stage} 階段綠" "$hib_log" "  階段 ${stage}：PASS、"
  done
  expect_contains "休眠：四個階段全部跑完（4/4）" "$hib_log" "4/4 階段綠"
  expect_contains "休眠：總判定" "$hib_log" "總判定：PASS"
  # `SCOPE_HIB_STAGES` 是開發用的「只跑一段」開關：它會令總表變成
  # 「部分執行」而**沒有** 4/4 那一行。上面兩條已經擋住它，這裡再明著驗
  # 一次，免得日後有人把 4/4 改成動態字串。
  expect_absent "休眠：不是部分執行" "$hib_log" "部分執行"

  # ------------------------------------- 2q · 關掉的對照（SCOPE_HIB_OFF=1）---
  #
  # C7 的退出條件之一：「`SCOPE_HIB_OFF=1` 時其他段落一行都不受影響」。
  #
  # 這一條不可以靠「我看過 log，好像沒有休眠」—— 那是一個沒有對照的「零」。
  # 所以量的是**掃描次數**：同一個 build、同樣 0.1 秒掃描間隔、同樣門檻 0，
  # 只差 `SCOPE_HIB_OFF`。關掉時一次都不掃；開著時一定會掃。
  #
  # 兩邊都要：只有「關掉時不掃」的話，一條壞掉的掃描鏈（永遠不掃）也會綠；
  # 只有「開著時會掃」的話，一個關不掉的休眠也會綠。
  local off_log="$OUT/hibernate-off.log"
  kill_scope
  SCOPE_HIB_OFF=1 SCOPE_HIB_TRACE=1 SCOPE_HIB_AFTER=0 SCOPE_HIB_SCAN=0.1 \
    SCOPE_QUIT_AFTER=6 "$APP" > "$off_log" 2>&1
  expect_contains "休眠：關掉時明講（SCOPE_HIB_OFF）" "$off_log" \
    "休眠：已關閉（SCOPE_HIB_OFF）"
  expect_absent "休眠：關掉時一次都沒有掃描" "$off_log" "休眠掃描"

  local on_log="$OUT/hibernate-on.log"
  kill_scope
  SCOPE_HIB_OFF=0 SCOPE_HIB_TRACE=1 SCOPE_HIB_AFTER=0 SCOPE_HIB_SCAN=0.1 \
    SCOPE_QUIT_AFTER=6 "$APP" > "$on_log" 2>&1
  expect_contains "休眠：開著時一定會掃描（對照）" "$on_log" "休眠掃描"
}


run_quit() {
  echo ""
  echo "== L3 · 正常結束（⌘Q 路徑）=="

  if [[ ! -x "$APP" ]]; then
    fail "找不到 $APP"
    return
  fi

  local before after quit_log exit_code
  before="$(crash_count)"
  quit_log="$OUT/quit.log"
  kill_scope
  rm -f "$quit_log"
  SCOPE_CEF_TRACE=1 SCOPE_QUIT_AFTER=4 "$APP" > "$quit_log" 2>&1
  exit_code=$?
  sleep 1
  after="$(crash_count)"

  expect_exit "退出碼 0" "$exit_code" "0"
  expect_absent "沒有新增 crash report" "$quit_log" "EXC_BREAKPOINT"
  if [[ "$before" == "$after" ]]; then
    pass "崩潰報告數量不變（${before}）"
  else
    fail "崩潰報告由 $before 增至 $after"
  fi

  local closes
  closes="$(grep -c "OnBeforeClose" "$quit_log" || true)"
  if [[ "$closes" -ge 1 ]]; then
    pass "退出前 browser 有關閉（OnBeforeClose $closes 次）"
  else
    fail "退出時沒有收到 OnBeforeClose —— 帶著活著的 browser 去 CefShutdown"
  fi
}

# ---------------------------------------------------------------------------

MODE="${1:-all}"
[[ "${1:-}" == "--build" ]] && MODE="all"

if [[ "$MODE" == "all" || "$MODE" == "--build" ]] && [[ "${1:-}" == "--build" ]]; then
  echo "== 重新組裝 =="
  "$ROOT/scripts/build-app.sh" || { echo "組裝失敗"; exit 1; }
fi

case "$MODE" in
  unit) run_unit ;;
  cef)  run_cef; run_quit ;;
  all|--build) run_unit; run_cef; run_quit ;;
  *) echo "用法：$0 [unit|cef|all|--build]"; exit 2 ;;
esac

echo ""
echo "──────────────"
echo "通過 $PASS · 失敗 $FAIL"
if [[ "$FAIL" -gt 0 ]]; then
  printf '失敗項目：%s\n' "${FAILED_NAMES[@]}"
  exit 1
fi
echo "全綠。"
