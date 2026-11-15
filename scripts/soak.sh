#!/bin/bash
#
# 長時間 soak：10 個真實網站連續跑 N 分鐘，期間輪換分頁、定期重新載入。
#
# 用法：
#   ./scripts/soak.sh              # 30 分鐘（M1 退出條件）
#   ./scripts/soak.sh 2            # 2 分鐘（改動量測台之後的快速驗證）
#
# 它會開一個視窗 30 分鐘，期間不要關它。用 caffeinate 擋住系統睡眠 ——
# 睡著了就不是 soak 了（計時器會停，量到的是一段空白）。
#
# 判定（全部寫在報告裡）：
#   - main 進程活著、沒有新 crash report
#   - renderer 非正常結束 0 次
#   - 主執行緒卡頓 0 次
#   - 記憶體相對基線增長 ≤ 35%
#   - 10 個分頁仍然在、≥ 7 個網站 readyState 正常
#
set -uo pipefail

# C4 之後，app 啟動會讀／寫使用者的預設會話。量測與診斷要由**固定狀態**
# 開始（否則上一次跑剩的分頁會改變 renderer 數與啟動時間），而且測試分頁
# 不應該寫進日常使用的會話。這裡完全關掉它（連資料庫都不開）。
export SCOPE_SESSION_OFF=1
# 同理：休眠預設關掉。soak 要跑「休眠循環」是 C8 的事（`SCOPE_SOAK_HIB=1`），
# 而在此之前，若休眠偷偷生效，30 分鐘內的分頁會被關掉，renderer 曲線與
# G5 的算術都會變成另一個故事。
if [ "${SCOPE_SOAK_HIB:-0}" = "1" ]; then
  export SCOPE_HIB_OFF=0
  export SCOPE_HIB_AFTER="${SCOPE_HIB_AFTER:-60}"
  # 休眠會寫快照 PNG。soak 是量測，不應該把九張圖留在使用者的
  # Application Support 裡（那些圖沒有人會看，而且會令下一次啟動的
  # 「快照清理」多一件事要做）。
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

# 舊實例一定要殺：Chromium 的 process singleton 會令第二次 init 回 false，
# 那時 app 照樣「跑得起來」但沒有引擎，soak 會量到一個空殼。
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
