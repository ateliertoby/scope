#!/bin/bash
# 跑 SCOPE_OBS_TEST，並且判斷「有沒有結論」。
#
# 為什麼需要外面這一層：診斷行程自己死掉（crash、OOM、被 trap）與「還在跑」
# 在 log 上長得一模一樣 —— 兩者都只是「沒有新輸出」。C1 開發時我自己造成過
# 一次 SIGTRAP，log 停在「已開 5 個分頁」，看起來像卡住，其實進程已經死了。
#
# 這個腳本負責三件事，缺一不可：
#   1. 有 timeout（不會永遠等）
#   2. 進程結束但沒有「結果：」這一行 → 判為 crash，大聲講，並指出最新報告
#   3. 保留 log 給人看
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
# CEF 的單例鎖被 SIGTERM 之後會殘留，令 CefInitialize 回 false，
# 然後整個 app 靜靜退回 StubSurface —— 那一輪的斷言會全部失去意義。
rm -f "$HOME/Library/Caches/app.scope.browser/SingletonLock" \
      "$HOME/Library/Caches/app.scope.browser/SingletonSocket" \
      "$HOME/Library/Caches/app.scope.browser/SingletonCookie"
rm -f "$LOG"

# 清掉 shell 的代理環境變數。
#
# 為什麼：真實使用時 app 由 Finder 啟動，**不會**繼承 shell 的 http_proxy；
# 而由這裡啟動時會繼承。實測差異極大 —— 同一個 wikipedia 主文件，
# 經沙箱代理 TTFB 10120ms，直連 102ms。量測環境與真實環境不一致，
# 量到的數字就沒有意义（C2 差一點把「代理」寫成「網站慢」）。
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

# 這一條是重點：exit code 0 也可能是「跑完但沒有跑到斷言」。
if ! grep -q "結果：" "$LOG"; then
  echo ""
  echo "★ 進程已結束（code=$CODE）但沒有輸出結論 —— 大概率是 crash，不是測試失敗。"
  REPORT=$(ls -t "$HOME/Library/Logs/DiagnosticReports/"Scope-*.ips 2>/dev/null | head -1)
  [ -n "$REPORT" ] && echo "  最新 crash report：$REPORT"
  exit 4
fi

exit "$CODE"
