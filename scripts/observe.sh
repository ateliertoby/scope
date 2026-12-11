#!/bin/bash
# 跑 SCOPE_OBS_TEST，有 timeout；進程結束但沒有「結果：」就判為 crash，並指出最新報告。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

APP="build/Scope.app"
LOG="${1:-/tmp/scope-obs.log}"
LIMIT=120

if [ ! -x "$APP/Contents/MacOS/Scope" ]; then
  echo "找不到 $APP —— 先跑 ./scripts/build-app.sh" >&2
  exit 1
fi

pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
sleep 1
# 殘留的單例鎖會令 CefInitialize 失敗，app 靜靜退回 StubSurface。
rm -f "$HOME/Library/Caches/app.scope.browser/SingletonLock" \
      "$HOME/Library/Caches/app.scope.browser/SingletonSocket" \
      "$HOME/Library/Caches/app.scope.browser/SingletonCookie"
rm -f "$LOG"

# 清掉 shell 的代理：由 Finder 啟動時不會繼承，而代理會大幅扭曲 TTFB。
# 要保留代理就跑 `SCOPE_OBS_KEEP_PROXY=1 ./scripts/observe.sh`。
if [ -z "${SCOPE_OBS_KEEP_PROXY:-}" ]; then
  unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
fi

SCOPE_OBS_TEST=1 "$APP/Contents/MacOS/Scope" > "$LOG" 2>&1 &
PID=$!

for _ in $(seq 1 "$LIMIT"); do
  kill -0 "$PID" 2>/dev/null || break
  sleep 1
done

if kill -0 "$PID" 2>/dev/null; then
  echo "逾時：$LIMIT 秒內沒有結論，直接殺掉（log 在 $LOG）" >&2
  kill -9 "$PID" 2>/dev/null
  tail -20 "$LOG" >&2
  exit 3
fi

wait "$PID"
CODE=$?
cat "$LOG"

# exit code 0 也可能是沒有跑到斷言。
if ! grep -q "結果：" "$LOG"; then
  echo ""
  echo "★ 進程已結束（code=$CODE）但沒有輸出結論 —— 大概率是 crash，不是測試失敗。"
  REPORT=$(ls -t "$HOME/Library/Logs/DiagnosticReports/"Scope-*.ips 2>/dev/null | head -1)
  [ -n "$REPORT" ] && echo "  最新 crash report：$REPORT"
  exit 4
fi

exit "$CODE"
