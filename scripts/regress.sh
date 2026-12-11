#!/bin/bash
# 回歸測試：L1 unit（swift test）、L2 cef（真的跑 app）、L3 quit（正常結束路徑）。
# 用法： ./scripts/regress.sh [unit|cef|all|--build]
#   cef = L2 + L3；--build = 先重建 .app 再跑全部；不給參數 = 全部
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
APP_BUNDLE="$ROOT/build/Scope.app"
OUT="/tmp/scope-regress"
mkdir -p "$OUT"

# 關掉會話，否則每一節都會恢復上一節的分頁。2m 自己用 SCOPE_SESSION_OFF=0 覆寫。
export SCOPE_SESSION_OFF=1
# 休眠預設關掉，否則 renderer 數等斷言會隨機紅。2q 自己用 SCOPE_HIB_OFF=0 覆寫。
export SCOPE_HIB_OFF=1

PASS=0
FAIL=0
FAILED_NAMES=()

pass() { PASS=$((PASS + 1)); echo "  ✅ $1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  ❌ $1"; }

expect_contains() {
  local name="$1" file="$2" pattern="$3"
  if grep -qF -- "$pattern" "$file"; then
    pass "$name"
  else
    fail "${name}（找不到：${pattern}）"
  fi
}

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

# 舊實例會鎖住 user data dir，令新實例的 `CefInitialize` 失敗。
kill_scope() {
  pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
  # 等它真的消失，不用固定 sleep：否則下一句 `open -a` 會把 URL 交給舊實例。
  local i=0
  while pgrep -f "Scope.app/Contents/MacOS/Scope" > /dev/null 2>&1 && [ "$i" -lt 50 ]; do
    sleep 0.2
    i=$((i + 1))
  done
  # SIGTERM 之後 `SingletonLock` 可能殘留，令 app 靜靜退回 StubSurface，CEF 斷言變成無意義的 PASS。
  rm -f "$HOME/Library/Caches/app.scope.browser/SingletonLock" \
        "$HOME/Library/Caches/app.scope.browser/SingletonSocket" \
        "$HOME/Library/Caches/app.scope.browser/SingletonCookie"
}

crash_count() {
  ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -c "^Scope-" || true
}

# 跑 app 並確保它成為前台：由 shell 直接執行 binary 時沒有 key window，
# nil-target 的選單動作會找不到 target。要用 `open -a` 才會激活。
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
  # 接受即時或 0.4 秒後讀到 1：報表的瞬間可能落在 CEF 完成建立之前。
  # 兩個讀數都是 0 仍然是失敗。
  if grep -qF -- "⌘T handled=true 之後 分頁數=1" "$keys_log" \
     || grep -qF -- "⌘T 稍後 分頁數=1" "$keys_log"; then
    pass "關光之後 ⌘T 仍然有效"
  else
    fail "關光之後 ⌘T 仍然有效（即時與稍後都是 0）"
    grep -F "⌘T" "$keys_log" | tail -3 | sed 's/^/      /'
  fi
  expect_exit "按鍵序列結束正常" "$exit_code" "0"

  # --- 2b. 關分頁的 teardown 路徑 --------------------------------------
  # `DoClose` 回傳 false 會令 CEF 關掉主視窗，app 自己退出而沒有 crash report。
  # 所以要驗進程活到最後，而且 `OnBeforeClose` 真的被呼叫。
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
  # `OnAfterCreated` 未到之前 CEF 仍握著 client 指標，不可以拆掉 client。
  # 2b 等建立完成才關，踩不到這條路徑，所以要斷言真的走到延後分支。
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
  # 鍵盤焦點必須在 CEF 的 `RenderWidgetHostViewCocoa`，交給外殼容器會打不到字而不報錯。
  # 中文輸入法要人手驗：合成事件沒有 marked text。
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
  # 單一分頁驗不到：CEF 建立 browser 時會自己搶焦點，一定要切換。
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

  # --- 2g. 多分頁：切換不重載、關閉放掉 renderer、resize -----------
  # 進程數用 PROC_ALL_PIDS：childpids 會少報。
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

  # --- 2h. 導航、選單狀態、命令面板 --------------------------------
  # 歷史用兩個本機檔案頁製造，不碰網絡。引擎不是 Chromium 就整個判失敗。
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
  # --- 2i. 觀測層：歸因、面板、匯出、隱私 --------------------------
  # 由 `scripts/observe.sh` 處理 timeout 與 crash 判斷；這裡斷言結論，並跨進程再讀報告檔。
  local obs_log="$OUT/observability.log"
  local obs_reports="$OUT/reports"
  kill_scope
  rm -f "$obs_log"
  rm -rf "$obs_reports"
  mkdir -p "$obs_reports"
  # 取樣成本的斷言受機器負載影響，所以印出當刻的負載。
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

  # 跨進程驗檔案契約：記憶體內的斷言看不到編碼與換行的問題。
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

  # 對照組：`SCOPE_OBS_OFF=1` 必須真的關掉資料路徑，否則 A/B 兩邊都是「開」。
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
  # --- 2j. 動作通道：新視窗連結、右鍵選單 --------------------
  # 要經 LaunchServices 激活：視窗不是 key 時，點擊不會傳給網頁。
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

  # --- 2k. 頁內搜尋（⌘F）--------------------------------------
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

  # --- 2l. 下載 ------------------------------------------------
  # `download-test.sh` 自己起 HTTP 伺服器、啟動 app、清理 Singleton。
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

  # --- 2m. 會話恢復 --------------------------------------------
  # 同一進程往返，再做 seed → kill -9 → 重開。
  # 使用者的真實會話先備份再還原；kill -9 那一段用 SCOPE_SESSION_PATH 指向暫存檔。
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

  # v1 來源要在 roundtrip 之前抓：roundtrip 一開啟真庫就會把它遷移成 v2。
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
    # 機器上沒有 v1 庫時，用 v1 的 DDL 造一個。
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
  # 唯一覆蓋「五秒自動寫入」的斷言，其他的都靠明確 flush。
  expect_contains "會話：節流自己寫入（沒有呼叫 flush）" "$roundtrip_log" "PASS  不用指令：節流自己寫了一次"
  expect_contains "會話：自動寫入的內容是 5 個分頁" "$roundtrip_log" "PASS  磁碟上已經是 5 個分頁（靠自動寫入）"
  expect_contains "會話：自動寫入也帶位置" "$roundtrip_log" "PASS  自動寫入也帶住位置"
  expect_contains "會話：往返結論" "$roundtrip_log" "結果：PASS"

  # 還原使用者的會話。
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
  # 第 3 個分頁用長頁，捲到 3000 才寫入，驗捲動位置跨重啟。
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
  # SIGKILL 不會走 applicationWillTerminate。
  kill -9 "$seed_pid" 2>/dev/null
  wait "$seed_pid" 2>/dev/null
  sleep 1
  # SIGKILL 之後 SingletonLock 一定會殘留。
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

  # 上面的 restore 經 `NSApp.terminate` 結束；直接讀資料庫，clean_exit 應該是 1。
  local clean_exit
  clean_exit="$(sqlite3 "$crash_db" "select value from session_meta where key='clean_exit';" 2>/dev/null)"
  if [ "$clean_exit" = "1" ]; then
    pass "會話：正常退出寫下 clean_exit = 1"
  else
    fail "會話：正常退出沒有寫 clean_exit（現在 ${clean_exit}）"
  fi

  # 正常退出之後再開一次，一樣要恢復 5 個。
  local clean_log="$OUT/session-clean-restore.log"
  SCOPE_SESSION_OFF=0 SCOPE_SESSION_PATH="$crash_db" SCOPE_SESSION_RESTORE=2 SCOPE_SESSION_EXPECT=5 \
    SCOPE_SESSION_QUIT=1 "$APP" > "$clean_log" 2>&1
  expect_contains "會話：正常退出之後仍然恢復 5 個" "$clean_log" "PASS  分頁數 5（現在 5）"
  expect_contains "會話：正常退出恢復結論" "$clean_log" "結果：PASS"

  # v1 → v2 遷移：版本是 2、分頁數與網址不變、舊行的 scroll_y 是 0（不是 NULL）。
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

  # 由外殼核對版本與網址次序，不經我們的程式碼。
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

  # 版本比 2 新 → 拒絕，當作沒有會話，而且不改動那個檔案。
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

  # --- 2n. 系統開啟網址 ----------------------------------------
  # 模擬（SCOPE_OPENURL_TEST）驗決策與接線；真實（browser-test.sh）驗 plist 宣告與 Apple Event。
  # browser-test.sh 會暫時移走使用者的會話資料庫（trap EXIT 還原），並重新登記 LaunchServices。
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

  # --- 2o. 拖放 ------------------------------------------------
  # 頁面的拖放目標屬於 Chromium，只驗登記；分頁列用假 `NSDraggingInfo`；拖出真的開視窗。
  # 真的用滑鼠拖放沒有自動化，要人手驗。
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
  expect_contains "拖放：最後一個分頁拖出成新視窗" "$drag_log" "PASS  最後一個分頁：判定是「新視窗」"
  expect_contains "拖放：primary 的視窗關掉" "$drag_log" "PASS  最後一個分頁：primary 的視窗已關"
  expect_contains "拖放：Dock 再開補回分頁" "$drag_log" "PASS  Dock 再開：primary 補回一個分頁"
  expect_contains "拖放：診斷結論" "$drag_log" "結果：PASS"

  # ---------------------------------------------------------------- 服務與分享 ----
  # 宣告不一致時，服務會出現在選單但按下去沒有反應，也沒有 log。
  # 由其他 app 觸發真服務要人手驗。
  local share_log="$OUT/share.log"
  rm -f "$share_log"
  kill_scope
  # 連續快速啟動新實例時，選單可能拿不到 window server 的視窗，所以要隔 3.5 秒。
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
  # 只斷言選單進入追蹤迴圈；視窗有沒有出現在螢幕上受環境影響，不計入結果。
  expect_contains "分享：選單進入追蹤迴圈" "$share_log" "PASS  分享：選單進入了追蹤迴圈"
  expect_contains "分享：診斷結論" "$share_log" "結果：PASS（"

  # ----------------------------------------------------------------- 啟動時間 ---
  # 只斷言分段 trace 還在，不斷言時間預算：機器忙時會令回歸不穩。
  local startup_log="$OUT/startup.log"
  rm -f "$startup_log"
  kill_scope
  SCOPE_STARTUP_TRACE=1 SCOPE_QUIT_AFTER=4 "$APP" > "$startup_log" 2>&1
  expect_contains "啟動：dlopen 分段" "$startup_log" "step dlopen framework"
  expect_contains "啟動：CefExecuteProcess 分段" "$startup_log" "step CefExecuteProcess"
  expect_contains "啟動：CefInitialize 分段" "$startup_log" "step CefInitialize"
  expect_contains "啟動：首頁里程碑" "$startup_log" "首頁載入完成"
  # 直接 grep 腳本本體：`grep -F` 對多行 pattern 是任何一行匹配就算中。
  expect_contains "啟動：量測腳本有預熱步" "$ROOT/scripts/startup.sh" "預熱，不計入"

  # ------------------------------------------------- 2p. 快照儲存 ---
  # 驗像素往返：白紙也是「一張圖」，所以斷言中心像素與顏色種類。
  # `SCOPE_HIB_DIR` 必須指向暫存目錄：這一節會刪檔與故意做壞檔。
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

  # ---------------------------------- 2q. 休眠、還原、守衛 -------
  # `hibernate-test.sh` 分四個階段、四次啟動，並自己對帳斷言條數。
  # 下面先驗逐條行為，最後再驗總表有沒有跑完。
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

  # ------------------------------------------------------ 2q · 還原 ------
  # 捲動位置要用 DOM 讀回：`scrollTo` 沒有回傳值，送出去了不等於捲到了。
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

  # ------------------------------------------------ 2q · 七個守衛 ------
  # 每條都要驗「原因就是它」與「放手之後真的會休眠」，少一半都可以假性全綠。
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
  # 前提不成立的話，上面的斷言會在另一個情況下通過。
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

  # ------------------------------------------------ 2q · 診斷台的總表 ---
  # 驗整個台有沒有跑完，抓得到提早結束的診斷。條數對帳在 `hibernate-test.sh`。
  for stage in guards budget wake guards2; do
    expect_contains "休眠：總表 ${stage} 階段綠" "$hib_log" "  階段 ${stage}：PASS、"
  done
  expect_contains "休眠：四個階段全部跑完（4/4）" "$hib_log" "4/4 階段綠"
  expect_contains "休眠：總判定" "$hib_log" "總判定：PASS"
  # `SCOPE_HIB_STAGES` 是開發用的部分執行，不可以漏進回歸。
  expect_absent "休眠：不是部分執行" "$hib_log" "部分執行"

  # ------------------------------------- 2q · 關掉的對照（SCOPE_HIB_OFF=1）---
  # 比較掃描次數：關掉時不掃、開著時會掃，兩邊都要驗。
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
