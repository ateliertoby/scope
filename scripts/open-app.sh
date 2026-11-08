#!/bin/bash
#
# 開 Scope，並且講清楚「開到咩程度」。
#
# 為甚麼要有這支腳本：`open -a` 有一個很壞的行為 —— 如果已經有一個實例在跑
# （哪怕它的視窗全部關掉、或者它是回歸測試用 SCOPE_SESSION_OFF=1 直接開的），
# `open -a` **只會把那個實例帶到前台**，不會開新視窗。畫面上就是「按了，冇反應」，
# 而指令的退出碼是 0。這正是「隻 app 冇開到」最常見的真相。
#
# 所以這裡把四件事分開講：
#   1. 有冇進程（冇 → 真的啟動失敗）
#   2. 有進程嘅話係邊個（由測試留低嘅？）
#   3. 開咗之後有冇即刻退出（圖示跳一下嗰種）
#   4. 產品自己嘅檔案有冇動（會話寫入 = 殼層真的活著）
#
# **不要以為可以用 `open --stdout`／`--env`**：這兩個旗標在 `open --help` 裡面
# 有寫，但實測對我們的 app 完全無效（`--env SCOPE_DUMP_AFTER=3` 唔生效、
# `--stdout` 嘅檔案 0 bytes，而 `open` 照樣回 0）。要睇 app 自己的輸出，
# 只有一條可靠的路：前台直接跑 binary（見下面的失敗提示）。
#
# 用法：
#   ./scripts/open-app.sh             # 冇實例就開；有實例就只帶到前台並報告
#   ./scripts/open-app.sh --restart   # 先殺掉舊實例（含殘留 SingletonLock）再開
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app"
CACHE="$HOME/Library/Caches/app.scope.browser"
DB="$HOME/Library/Application Support/Scope/Default/session.db"
PATTERN="Scope.app/Contents/MacOS/Scope"
FOREGROUND="$APP/Contents/MacOS/Scope"

RESTART=0
[[ "${1:-}" == "--restart" ]] && RESTART=1

if [[ ! -x "$APP/Contents/MacOS/Scope" ]]; then
  echo "✗ 找不到 $APP/Contents/MacOS/Scope（先跑 ./scripts/build-app.sh）" >&2
  exit 1
fi

running_pids() { pgrep -f "$PATTERN" 2>/dev/null | tr '\n' ' '; }

# 在螢幕上的視窗數（不需要任何權限；見 scripts/window-list.swift）。
# 這是「app 有冇開到」唯一客觀的判準：進程活著不等於有窗。
window_count() {
  local pid="$1"
  [[ -z "$pid" ]] && { echo 0; return; }
  swift "$ROOT/scripts/window-list.swift" "$pid" 2>/dev/null | awk -F= '/^count=/{print $2}' | tail -1
}

clear_singleton() {
  # 只搬走，不刪（與 build-app.sh／browser-test.sh 同一條規矩）。
  # 這三個 symlink 由 Chromium 建立；留著會令下一次 CefInitialize 失敗，
  # 而症狀只是「app 開到但乜都冇」。
  local name
  for name in SingletonLock SingletonSocket SingletonCookie; do
    [[ -e "$CACHE/$name" || -L "$CACHE/$name" ]] || continue
    mv "$CACHE/$name" "$CACHE/$name.stale.$(date +%s)" 2>/dev/null || true
  done
}

# 失敗時給「下一步」，不給假證據。
# 經 LaunchServices 啟動時 app 的 stdout/stderr 拿不到（見檔頭），所以這裡
# 不印一個永遠空白的 log —— 那會令人以為「app 乜都冇講」。
explain_failure() {
  echo "  ── 要睇原因，跑這兩條 ──"
  echo "    \"$FOREGROUND\"                    # 前台跑，輸出直接見到"
  echo "    ls -lt ~/Library/Logs/DiagnosticReports/ | head -3   # 有冇 crash report"
  echo "    log show --last 2m --predicate 'process == \"Scope\"' # 要喺你自己的 Terminal 跑（沙箱內唔可用）"
}

PIDS="$(running_pids)"
if [[ -n "${PIDS// /}" ]]; then
  echo "• 已經有一個 Scope 在跑（pid ${PIDS% }）"
  if [[ "$RESTART" == "0" ]]; then
    open -a "$APP" 2>/dev/null
    sleep 1
    local_windows="$(window_count "${PIDS%% *}")"
    echo "  它現在在螢幕上的視窗數：${local_windows:-?}"
    if [[ "${local_windows:-0}" == "0" ]]; then
      echo '  ✗ 有進程、但**沒有任何視窗** —— 這就是「按了冇反應」的真相。'
      echo '  最常見的原因：上一次把最後一個分頁拖出去（視窗關掉、app 唔退出），'
      echo '  或者回歸測試用 SCOPE_SESSION_OFF=1 開了一個唔寫會話的實例。'
      echo '  重開：./scripts/open-app.sh --restart'
    else
      echo '  （有視窗，所以它應該在你螢幕上；見不到就係 Space／遮蓋問題）'
    fi
    echo '  註：`open -a` 對已在跑的實例只會帶到前台，不會開新視窗。'
    exit 0
  fi
  echo "• --restart：先殺掉它"
  pkill -f "$PATTERN" 2>/dev/null
  waited=0
  while pgrep -f "$PATTERN" > /dev/null 2>&1 && [[ "$waited" -lt 50 ]]; do
    sleep 0.2
    waited=$((waited + 1))
  done
  for pid in $(running_pids); do
    kill -9 "$pid" 2>/dev/null || true
  done
fi

clear_singleton

MTIME_BEFORE=0
[[ -f "$DB" ]] && MTIME_BEFORE="$(stat -f %m "$DB")"

echo "• 經 LaunchServices 啟動（與 Finder 雙擊同一條路）"
if ! open -a "$APP" 2>/dev/null; then
  echo "✗ open 失敗（LaunchServices 拒絕）。試：open \"$APP\"" >&2
  exit 1
fi

# 等進程出現（不要固定 sleep：慢機／滿載時會差幾秒）
i=0
while [[ -z "$(running_pids)" && "$i" -lt 50 ]]; do
  sleep 0.2
  i=$((i + 1))
done

PIDS="$(running_pids)"
if [[ -z "${PIDS// /}" ]]; then
  echo "✗ 十秒內沒有進程 —— 這一次是真的啟動失敗。"
  explain_failure
  exit 1
fi

echo "✓ 進程：pid ${PIDS% }（等了 $((i * 2 / 10)) 秒）"
echo "  狀態：$(lsappinfo info -app app.scope.browser 2>/dev/null | head -1 | sed 's/^ *//')"

# 圖示跳一下然後消失 = 進程起來又即刻退出。這個要單獨驗，因為「有 pid」
# 這一刻是會中的，3 秒後才知真相。
sleep 3
if [[ -z "$(running_pids)" ]]; then
  echo "✗ 啟動後 3 秒內就退出了（圖示跳一下那種）"
  explain_failure
  exit 1
fi
echo "✓ 3 秒後仍然活著"

WINDOWS="$(window_count "${PIDS%% *}")"
if [[ "${WINDOWS:-0}" == "0" ]]; then
  echo "✗ 進程活著，但螢幕上**沒有視窗** —— 這正是「app 冇開到」的樣子。"
  swift "$ROOT/scripts/window-list.swift" "${PIDS%% *}" 2>/dev/null | sed 's/^/  /'
  explain_failure
  exit 1
fi
echo "✓ 螢幕上有 ${WINDOWS} 個視窗："
swift "$ROOT/scripts/window-list.swift" "${PIDS%% *}" 2>/dev/null | grep '^window' | sed 's/^/  /'


# 會話檔有動 = 殼層真的起來並開始追蹤（產品自己寫的檔案）。
#
# 只印「有動」，不印「未動」：這是 5 秒合併式節流，而且**沒有變更就不會寫**，
# 所以「未動」甚麼都證明不了 —— 印出來只會令人以為有問題（第一版就是這樣）。
if [[ -f "$DB" ]]; then
  j=0
  while [[ "$(stat -f %m "$DB")" == "$MTIME_BEFORE" && "$j" -lt 15 ]]; do
    sleep 0.2
    j=$((j + 1))
  done
  if [[ "$(stat -f %m "$DB")" != "$MTIME_BEFORE" ]]; then
    echo "✓ 會話已更新 —— 殼層在追蹤分頁（現在 $(sqlite3 "$DB" "select count(*) from session_tabs;" 2>/dev/null || echo '?') 個）"
  fi
fi

echo ""
echo "如果上面全部 ✓ 但你仍然見不到視窗："
echo "  - 可能開在另一個 Space／全螢幕的另一頁（Control+↑ 看所有 Space）"
echo "  - 也可能被其他視窗完全遮住：按 ⌘Tab 或點 Dock 上的 Scope"
