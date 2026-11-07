#!/bin/bash
# C5：預設瀏覽器與「系統開啟網址」的驗收。
#
# 為甚麼要由外殼做（而不是 app 內部診斷）：
#   1. 冷啟動那條路（app 未開時 `open -a`）沒有環境變數可用 —— 實測
#      `open` **不繼承** shell 的 env，所以內部診斷收不到指令。
#   2. 「系統有沒有把我們當瀏覽器」是 LaunchServices 的狀態，只有由外問
#      才看得到（app 自己說自己已登記不算證據）。
#
# 這一支腳本會：
#   - 改動 LaunchServices 登記（`lsregister -f`）
#   - 為了隔離，暫時移走使用者的會話資料庫，跑完一定還原（trap EXIT）
#   - 以固定 URL 開幾個分頁 → 由外殼直接讀 sqlite 核對
# 不會改動使用者的預設瀏覽器（那是使用者的決定）。
#
# 用法： ./scripts/browser-test.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app"
EXE="$APP/Contents/MacOS/Scope"
OUT="${TMPDIR:-/tmp}/scope-browser-test"
DB="$HOME/Library/Application Support/Scope/Default/session.db"
SINGLETON_DIR="$HOME/Library/Caches/app.scope.browser"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

COLD_URL="https://scope-c5.invalid/cold"
WARM_URL="https://scope-c5.invalid/warm"
FILE_PATH="$ROOT/Resources/selftest.html"

PASS=0
FAIL=0

pass() { echo "PASS  $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL  $1"; FAIL=$((FAIL + 1)); }

mkdir -p "$OUT"

# 這個腳本**不刪任何檔案**，只搬。
#
# 原因不是潔癖：受限環境（沙箱、某些 MDM）會擋「一次刪太多」的 rm，而且
# 那個失敗發生在 `set -e` 之下就會令整支腳本靜靜中止 —— 在回歸裡面跑的時候
# 它剛好是第 51 個刪除目標，於是「單獨跑全綠、在回歸裡全紅」，看起來像產品
# 壞了。搬去暫存區同樣得到乾淨狀態，而且可以完整還原。
STASH="$(mktemp -d "${TMPDIR:-/tmp}/scope-browser-stash.XXXXXX")"
mkdir -p "$STASH/original" "$STASH/produced" "$STASH/singleton"

if [ ! -x "$EXE" ]; then
  echo "error: 找不到 ${EXE}（先跑 ./scripts/build-app.sh --register）" >&2
  exit 1
fi

# ---------------------------------------------------------------- 隔離與善後
kill_scope() {
  pkill -9 -f "build/Scope.app/Contents/MacOS/Scope" 2>/dev/null || true
  # 等它真的消失，不要用固定 sleep。
  #
  # 固定 sleep 0.8 在回歸裡（機器剛跑完十幾段 CEF）有時不夠：舊進程還在，
  # 下一句 `open -a` 就只是把 URL 交給**那個舊實例**。如果那個實例是回歸
  # 用 `SCOPE_SESSION_OFF=1` 直接開的，它永遠不會寫會話資料庫 ——
  # 症狀是「等不到會話資料庫（app 沒有起來？）」，而 app 其實活著
  # （第 6 節的 Apple Event 照樣收到）。2026-11-07 就是這樣紅了 8 條。
  local i=0
  while pgrep -f "build/Scope.app/Contents/MacOS/Scope" > /dev/null 2>&1 && [ "$i" -lt 50 ]; do
    sleep 0.2
    i=$((i + 1))
  done
  # kill -9 一定會留下 SingletonLock，下一次 CefInitialize 會靜靜失敗，
  # 而症狀是「app 開了但沒有視窗」。搬走而不是刪（見上面 STASH 的說明）。
  local name
  for name in SingletonLock SingletonSocket SingletonCookie; do
    if [ -e "$SINGLETON_DIR/$name" ]; then
      mv "$SINGLETON_DIR/$name" "$STASH/singleton/$name" 2>/dev/null || true
    fi
  done
  return 0
}

# 把「測試期間產生的」會話搬到 $STASH/produced，再把原本的搬回去。
stash_session() {
  local suffix
  for suffix in "" "-wal" "-shm"; do
    if [ -e "$DB$suffix" ]; then
      mv "$DB$suffix" "$STASH/produced/session.db$suffix" 2>/dev/null || true
    fi
  done
  return 0
}

restore_session() {
  kill_scope
  stash_session
  local suffix restored=0
  for suffix in "" "-wal" "-shm"; do
    if [ -e "$STASH/original/session.db$suffix" ]; then
      mv "$STASH/original/session.db$suffix" "$DB$suffix" 2>/dev/null && restored=1
    fi
  done
  if [ "$restored" = "1" ]; then
    echo "（已還原使用者的會話資料庫）"
  else
    echo "（原本沒有會話資料庫，保持沒有；測試產生的那份在 ${STASH}/produced）"
  fi
  return 0
}
trap restore_session EXIT

# 先把使用者現有的會話搬走（不是刪）。
for suffix in "" "-wal" "-shm"; do
  if [ -e "$DB$suffix" ]; then
    mv "$DB$suffix" "$STASH/original/session.db$suffix" 2>/dev/null || true
  fi
done

kill_scope
stash_session

db_tabs() {
  sqlite3 "$DB" "select count(*) from session_tabs;" 2>/dev/null || echo 0
}

db_rows() {
  sqlite3 "$DB" "select position || '|' || is_active || '|' || url from session_tabs order by position;" 2>/dev/null || true
}

# 會話是 5 秒合併式節流寫入，所以「等」是正常的；不是 sleep 固定的秒數。
wait_for_tabs() {
  local want="$1" limit="${2:-25}" i=0
  while [ "$i" -lt "$limit" ]; do
    if [ "$(db_tabs)" -ge "$want" ] 2>/dev/null; then return 0; fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

# ---------------------------------------------------------------- 1. 宣告
echo "== 1. Info.plist 的宣告 =="
if plutil -lint "$APP/Contents/Info.plist" > /dev/null 2>&1; then
  pass "Info.plist 格式正確"
else
  fail "Info.plist 格式錯誤"
fi

scheme0="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "$APP/Contents/Info.plist" 2>/dev/null || true)"
scheme1="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:1' "$APP/Contents/Info.plist" 2>/dev/null || true)"
if [ "$scheme0" = "http" ] && [ "$scheme1" = "https" ]; then
  pass "宣告了 http 與 https"
else
  fail "CFBundleURLSchemes 不對（${scheme0:-空} / ${scheme1:-空}）"
fi

rank="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:LSHandlerRank' "$APP/Contents/Info.plist" 2>/dev/null || true)"
if [ "$rank" = "Default" ]; then
  pass "LSHandlerRank = Default（可以當預設）"
else
  fail "LSHandlerRank 不是 Default（現在 ${rank:-空}）"
fi

doc="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDocumentTypes:0:LSItemContentTypes:0' "$APP/Contents/Info.plist" 2>/dev/null || true)"
if [ "$doc" = "public.html" ]; then
  pass "宣告了 public.html（雙擊 .html 的候選）"
else
  fail "沒有宣告 public.html（現在 ${doc:-空}）"
fi

# ---------------------------------------------------------------- 2. 登記
echo ""
echo "== 2. LaunchServices 登記 =="
"$LSREGISTER" -f "$APP"
sleep 1

LS_OUT="$OUT/ls.txt"
if swift "$ROOT/scripts/ls-handlers.swift" > "$LS_OUT" 2>/dev/null; then
  if grep -qE '^http handlers=.*app\.scope\.browser' "$LS_OUT"; then
    pass "系統把 Scope 列為 http 的處理程式（預設瀏覽器清單看得到）"
  else
    fail "系統未把 Scope 列為 http 的處理程式"
    grep -E '^http ' "$LS_OUT" | sed 's/^/    /'
  fi
  if grep -qE '^public.html viewers=.*app\.scope\.browser' "$LS_OUT"; then
    pass "系統把 Scope 列為 public.html 的候選"
  else
    fail "系統未把 Scope 列為 public.html 的候選"
    grep -E '^public\.html ' "$LS_OUT" | sed 's/^/    /'
  fi
  # 只是報告，不是斷言：改預設是使用者的決定。
  grep -E '^(http|public\.html) default=' "$LS_OUT" | sed 's/^/    （現況）/'
else
  fail "ls-handlers.swift 跑不起來（swift 編譯失敗？）"
fi

# ---------------------------------------------------------------- 3. 冷啟動
echo ""
echo "== 3. 冷啟動（app 未開）帶網址 =="
kill_scope
stash_session

# 前提：真的沒有舊實例在跑。
#
# 沒有這一行，「等不到會話資料庫」會指向錯的方向（以為 app 起不來），
# 而實際上是「open -a 把 URL 交給了另一個沒有寫入權限的舊實例」。
if pgrep -f "build/Scope.app/Contents/MacOS/Scope" > /dev/null 2>&1; then
  fail "前提：冷啟動之前沒有殘留的 Scope 進程（現在 $(pgrep -f 'build/Scope.app/Contents/MacOS/Scope' | tr '\n' ' ')）"
else
  pass "前提：冷啟動之前沒有殘留的 Scope 進程"
fi

if open -a "$APP" "$COLD_URL" 2>"$OUT/open-cold.err"; then
  pass "open -a 成功送出要求"
else
  fail "open -a 失敗：$(cat "$OUT/open-cold.err")"
fi

if wait_for_tabs 1; then
  pass "app 有寫入會話（表示真的開了）"
else
  fail "等不到會話資料庫（app 沒有起來？現在進程：$(pgrep -fl 'Scope.app/Contents/MacOS/Scope' | tr '\n' ' ' | cut -c1-200)）"
  echo "    （資料庫）$(ls -la "$DB" 2>&1 | head -2)" | sed 's/^/    /'
fi

# 紀錄：這一個實例繼承了哪些 SCOPE_ 環境變數。
#
# 為甚麼要印：0 bytes 的 session.db 代表「商店根本沒有被打開」，而唯一
# 令它不開的就是 `SCOPE_SESSION_OFF`。但 `open -a` 應該不繼承 shell 的
# 環境（C5 發現 1），所以「有繼承」本身就是一條重要線索。這一行是紀錄，
# 不是斷言 —— 它只是把下一次失敗從「猜」變成「看」。
app_pid="$(pgrep -f 'build/Scope.app/Contents/MacOS/Scope' | head -1 || true)"
if [ -n "${app_pid:-}" ]; then
  env_seen="$(ps eww -o command= -p "$app_pid" 2>/dev/null | tr ' ' '\n' | grep '^SCOPE_' | tr '\n' ' ' || true)"
  echo "    （app 繼承的 SCOPE_ 變數）${env_seen:-（沒有）}" | sed 's/^/    /'
fi

sleep 1
rows="$(db_rows)"
count="$(db_tabs)"
if [ "$count" = "1" ]; then
  pass "只有一個分頁（沒有先開一個空白頁）"
else
  fail "分頁數是 ${count}，應該是 1 —— 冷啟動多開了一個空白頁"
  echo "    $rows" | sed 's/^/    /'
fi

cold_url="$(sqlite3 "$DB" "select url from session_tabs order by position limit 1;" 2>/dev/null || true)"
if [ "$cold_url" = "$COLD_URL" ]; then
  pass "那一個分頁就是送進來的網址"
else
  fail "分頁的網址是「${cold_url}」，應該是 $COLD_URL"
fi

if printf '%s' "$rows" | grep -q "about:blank"; then
  fail "留下了 about:blank（冷啟動那一個空白分頁沒有被換掉）"
else
  pass "沒有留下 about:blank"
fi

# ---------------------------------------------------------------- 4. 暖啟動
echo ""
echo "== 4. 暖啟動（app 已開）帶網址 =="
if open -a "$APP" "$WARM_URL" 2>"$OUT/open-warm.err"; then
  pass "open -a 成功送出要求"
else
  fail "open -a 失敗：$(cat "$OUT/open-warm.err")"
fi

if wait_for_tabs 2; then
  pass "多了一個分頁"
else
  fail "分頁數沒有變成 2（現在 $(db_tabs)）"
fi

warm_url="$(sqlite3 "$DB" "select url from session_tabs order by position limit 1 offset 1;" 2>/dev/null || true)"
if [ "$warm_url" = "$WARM_URL" ]; then
  pass "新分頁的網址正確"
else
  fail "新分頁的網址是「${warm_url}」，應該是 $WARM_URL"
fi

active_index="$(sqlite3 "$DB" "select position from session_tabs where is_active = 1;" 2>/dev/null || true)"
if [ "$active_index" = "1" ]; then
  pass "新分頁取得焦點（active 在第 2 個）"
else
  fail "active 在「${active_index}」，應該是第 2 個"
fi

# ---------------------------------------------------------------- 5. 檔案
echo ""
echo "== 5. 用 Scope 開啟一個 .html 檔案（Finder 雙擊那一條）=="
if open -a "$APP" "$FILE_PATH" 2>"$OUT/open-file.err"; then
  pass "open -a 成功送出檔案"
else
  fail "open -a 失敗：$(cat "$OUT/open-file.err")"
fi

if wait_for_tabs 3; then
  pass "檔案開了一個新分頁"
else
  fail "分頁數沒有變成 3（現在 $(db_tabs)）"
fi

file_url="$(sqlite3 "$DB" "select url from session_tabs order by position limit 1 offset 2;" 2>/dev/null || true)"
case "$file_url" in
  file://*selftest.html*) pass "新分頁是那個檔案（${file_url}）" ;;
  *) fail "新分頁的網址是「${file_url}」，應該是那個 .html" ;;
esac

# ---------------------------------------------------------------- 6. 路徑歸屬
echo ""
echo "== 6. Apple Event 這條路（app 內部診斷）=="
#
# 為甚麼還要多跑一次：第 3～5 節驗的是「結果對不對」，但這一代 macOS 的
# AppKit 會自己把 GURL 轉給 application(_:open:) —— 所以就算我們的
# NSAppleEventManager 登記整段壞掉，第 3～5 節照樣全綠（控制組實驗正是
# 這樣）。這一節由 app 自己分別數兩條入口，才驗得到 handler 是活的。
kill_scope
WARM_LOG="$OUT/warm-diag.log"
: > "$WARM_LOG"
SCOPE_SESSION_OFF=1 SCOPE_OPENURL_WARM_TEST=6 SCOPE_OPENURL_EXPECT="$WARM_URL" \
  SCOPE_OPENURL_QUIT=1 "$EXE" > "$WARM_LOG" 2>&1 &
DIAG_PID=$!
i=0
while [ "$i" -lt 40 ] && ! grep -q "OPENURL-READY" "$WARM_LOG" 2>/dev/null; do
  sleep 1
  i=$((i + 1))
done
if grep -q "OPENURL-READY" "$WARM_LOG" 2>/dev/null; then
  pass "診斷台已就緒（${i} 秒）"
else
  fail "診斷台沒有就緒（見 ${WARM_LOG}）"
fi

open -a "$APP" "$WARM_URL" 2>/dev/null || true
i=0
while [ "$i" -lt 30 ] && ! grep -q "結果：" "$WARM_LOG" 2>/dev/null; do
  sleep 1
  i=$((i + 1))
done
if grep -q "PASS  網址是系統經 application(_:open:) 送進來的" "$WARM_LOG" 2>/dev/null; then
  pass "網址是系統經 application(_:open:) 送進來的（不是測試自己塞的）"
else
  fail "application(_:open:) 沒有收到網址（系統那條路斷了）"
  grep -E "FAIL|結果" "$WARM_LOG" | sed 's/^/    /'
fi
if grep -q "結果：PASS" "$WARM_LOG" 2>/dev/null; then
  pass "內部診斷結論 PASS"
else
  fail "內部診斷不是 PASS"
  grep -E "PASS|FAIL|結果" "$WARM_LOG" | sed 's/^/    /'
fi
kill -9 "$DIAG_PID" 2>/dev/null || true
wait "$DIAG_PID" 2>/dev/null || true

# ---------------------------------------------------------------- 總結
echo ""
echo "=== 最後狀態 ==="
db_rows | sed 's/^/    /'
echo ""
if [ "$FAIL" = "0" ]; then
  echo "總判定：PASS（$PASS 條）"
  exit 0
else
  echo "總判定：FAIL（$PASS 通過、$FAIL 失敗）"
  exit 1
fi
