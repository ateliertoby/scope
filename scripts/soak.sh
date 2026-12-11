#!/bin/bash
# 長時間 soak：10 個真實網站，輪換分頁、定期重新載入。期間不要關視窗。
# 用法： ./scripts/soak.sh [分鐘]    # 預設 30
# 判定條件寫在報告裡。
set -uo pipefail

# 由固定狀態開始，也不把測試分頁寫進使用者的會話。
export SCOPE_SESSION_OFF=1
# 休眠預設關掉，否則 renderer 曲線會變；要跑休眠循環就設 `SCOPE_SOAK_HIB=1`。
if [ "${SCOPE_SOAK_HIB:-0}" = "1" ]; then
  export SCOPE_HIB_OFF=0
  export SCOPE_HIB_AFTER="${SCOPE_HIB_AFTER:-60}"
  # 快照不可以留在使用者的 Application Support。
  export SCOPE_HIB_DIR="${SCOPE_HIB_DIR:-/tmp/scope-soak/snapshots}"
else
  export SCOPE_HIB_OFF=1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
MINUTES="${1:-30}"
REPORT="${SCOPE_SOAK_REPORT:-/tmp/scope-soak/report.txt}"

if [[ ! -x "$APP" ]]; then
  echo "error: 找不到 ${APP}（先跑 ./scripts/build-app.sh）" >&2
  exit 1
fi

# 舊實例一定要殺：process singleton 會令第二次 init 失敗，soak 會量到沒有引擎的空殼。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
sleep 1

mkdir -p "$(dirname "$REPORT")"
rm -f "$REPORT"

echo "== Soak：${MINUTES} 分鐘，10 個真實網站 =="
echo "報告：$REPORT"
echo "（會開一個視窗到結束；期間請不要關它）"
echo ""

start=$(date +%s)
# -d 顯示、-i 閒置、-m 磁碟、-s 系統：全部擋住，否則計時器會停。
SCOPE_SOAK_MINUTES="$MINUTES" SCOPE_SOAK_REPORT="$REPORT" \
  caffeinate -dims "$APP"
code=$?
elapsed=$(( $(date +%s) - start ))

echo ""
echo "== 退出 =="
echo "  退出碼 ${code}（0 = PASS 且走正常 quit 流程）"
echo "  實際運行 $((elapsed / 60)) 分 $((elapsed % 60)) 秒"

if [[ -f "$REPORT" ]]; then
  echo ""
  sed -n '/== 總結 ==/,$p' "$REPORT"
else
  echo "  找不到報告檔：${REPORT}（可能在載入階段就失敗）" >&2
fi

exit "$code"
