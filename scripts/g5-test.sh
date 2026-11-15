#!/bin/bash
#
# G5 量測：10 個真實網站、9 個休眠、三個相位（M3 C8）。
#
# 為甚麼是一支腳本而不是一條命令：這個量測的**協定**本身就是結論的一部分
# （三個相位、每個相位靜置 10 分鐘、取樣 5 次、判定用 B−C）。打在終端裡的
# 一次性命令沒有記錄，兩星期後就只記得「好似量過 G5」。
#
# 用法：
#   ./scripts/g5-test.sh                  # 每個相位靜置 10 分鐘（約 35 分鐘）
#   ./scripts/g5-test.sh 20               # 每個相位 20 秒（驗證量測台，不是量 G5）
#
# 判定用的是 B−C：同樣去過那九個站、同樣的快取，唯一的分別是有沒有那九個
# 休眠分頁。B−A 會把「去過九個站本身的成本」（網絡快取、TLS、主進程簿記）
# 算成休眠的成本 —— 實測那一段是幾十至一百幾十 MB，而九個休眠分頁總共
# 一兩 MB。詳見 `Sources/Browser/G5Budget.swift` 的檔頭。
#
# 期間請不要在同一部機上跑 build、測試或其他量測：它們會抢 CPU，而
# 「靜置 10 分鐘」量的是記憶體**穩定**之後的數字。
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

# 舊實例一定要殺：Chromium 的 process singleton 會令第二次 init 回 false，
# 那時 app 照樣「跑得起來」但沒有引擎，量到的是空殼。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
sleep 1
rm -rf "$WORK"
mkdir -p "$WORK"
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null

echo "== G5：10 個真站、9 個休眠、靜置 ${SETTLE}s／相位 =="
echo "   報告：$LOG"
echo "   （約 $(( (SETTLE * 3 + 180) / 60 )) 分鐘；期間請不要跑 build 或測試）"
echo ""

# SCOPE_SESSION_OFF=1：不讀也不寫使用者的會話（否則會由上次的分頁開始）。
# SCOPE_HIB_DIR：快照寫去暫存目錄，不留在 Application Support。
# 門檻 100 秒：頁面載入（loading 守衛）之後才有機會休眠，而 100 秒足夠
# 載完十個站；再長就會令同一次量測多等幾分鐘而學不到新東西。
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
