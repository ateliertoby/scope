#!/bin/bash
# 記憶體量測：10 個真實網站、9 個休眠、三個相位。判定用 B−C，理由見 `G5Budget.swift`。
# 用法： ./scripts/g5-test.sh [每個相位靜置秒數]    # 預設 600（約 35 分鐘）；20 只驗量測台
# 期間不要在同一部機跑 build、測試或其他量測。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
SETTLE="${1:-${SCOPE_G5_SETTLE:-600}}"
WORK="${SCOPE_G5_DIR:-$(mktemp -d /tmp/scope-g5-XXXXXX)}"
LOG="$WORK/g5.log"

if [[ ! -x "$APP" ]]; then
  echo "error: 找不到 ${APP}（先跑 ./scripts/build-app.sh）" >&2
  exit 1
fi

# 舊實例會令第二次 init 失敗，量到的是沒有引擎的空殼。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
sleep 1
rm -rf "$WORK"
mkdir -p "$WORK"
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null

echo "== G5：10 個真站、9 個休眠、靜置 ${SETTLE}s／相位 =="
echo "   報告：$LOG"
echo "   （約 $(( (SETTLE * 3 + 180) / 60 )) 分鐘；期間請不要跑 build 或測試）"
echo ""

# 會話關掉，快照寫去暫存目錄，都不碰使用者的資料。
# 門檻 100 秒足夠載完十個站，再長只會令量測更慢。
SCOPE_SESSION_OFF=1 \
SCOPE_HIB_OFF=0 \
SCOPE_HIB_AFTER="${SCOPE_HIB_AFTER:-100}" \
SCOPE_HIB_SCAN="${SCOPE_HIB_SCAN:-5}" \
SCOPE_HIB_DIR="$WORK/snapshots" \
SCOPE_G5_TEST=1 \
SCOPE_G5_SETTLE="$SETTLE" \
SCOPE_G5_QUIT=1 \
  caffeinate -dims "$APP" > "$LOG" 2>&1
code=$?

echo ""
echo "== 結果 =="
grep -E "^(PASS|FAIL)  |^結果：|^\[g5\]|^  相位|^  C 相位|^  快照|^  B−|^  額外記憶體|^  判定" "$LOG"
echo ""
echo "  退出碼 $code（0 = PASS）"
echo "  快照：$(find "$WORK/snapshots" -name '*.png' 2>/dev/null | wc -l | tr -d ' ') 個，$(du -sk "$WORK/snapshots" 2>/dev/null | awk '{print $1}') KB"
exit "$code"
