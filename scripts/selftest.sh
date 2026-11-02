#!/bin/bash
# 跑 C0 的驗收：組一個含 CEF 的 Scope.app，然後在裡面跑自我測試。
#
# 用法： ./scripts/selftest.sh [debug|release]
#
# 為什麼要一個獨立腳本：自我測試的執行檔叫 ScopeSelfTest，而 CEF 是用
# **進程名**去拼 helper 名字的，所以要額外造一組 ScopeSelfTest Helper*.app。
# 這件事只在診斷時需要，正式 build 不應該有那些多餘的 bundle。
#
# 退出碼：0 = 全綠；1 = 有檢查失敗；2 = 環境限制 exec（結果不可信，不是程式錯）

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app"
REPORT="/tmp/scope-selftest-report.txt"
STDERR_LOG="/tmp/scope-selftest-stderr.log"

SCOPE_SELFTEST_HELPERS=1 "$ROOT/scripts/build-app.sh" "${1:-debug}" > /dev/null

rm -f "$REPORT" "$STDERR_LOG" /tmp/scope-helper-launch.log

STATUS=0
SCOPE_SELFTEST_SECONDS="${SCOPE_SELFTEST_SECONDS:-6}" \
  "$APP/Contents/MacOS/ScopeSelfTest" > /dev/null 2>"$STDERR_LOG" || STATUS=$?

echo "--- 報告（${REPORT}）---"
cat "$REPORT" 2>/dev/null || echo "（自我測試沒有寫出報告，可能一啟動就崩潰）"

if [[ "$STATUS" != "0" ]]; then
  echo ""
  echo "--- 錯誤輸出（最後 8 行，完整內容在 ${STDERR_LOG}）---"
  tail -8 "$STDERR_LOG" 2>/dev/null || true
fi

exit "$STATUS"
