#!/bin/bash
# 產生一份真實的用量報告，網站與等待時間固定，報告之間才可以比較。
# 用法： ./scripts/report.sh [輸出路徑 .md|.json]    # 預設寫到 docs/reports/
# 環境變數：SCOPE_REPORT_SITES="https://a,https://b"、SCOPE_REPORT_SECONDS（預設 75）
set -euo pipefail

# 由固定狀態開始，也不把測試分頁寫進使用者的會話。
export SCOPE_SESSION_OFF=1

cd "$(dirname "$0")/.."

APP="build/Scope.app"
DATE="$(date +%F)"
OUT="${1:-docs/reports/${DATE}-observability.md}"
SECONDS_TO_SAMPLE="${SCOPE_REPORT_SECONDS:-75}"

DEFAULT_SITES="https://example.com,https://en.wikipedia.org/wiki/Web_browser,https://www.python.org,https://news.ycombinator.com,https://swift.org"
SITES="${SCOPE_REPORT_SITES:-$DEFAULT_SITES}"

if [ ! -d "$APP" ]; then
  echo "找不到 ${APP} —— 先跑 ./scripts/build-app.sh" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT")"
JSON_OUT="${OUT%.*}.json"

# 1) 收掉舊實例並清單例鎖，否則 app 退回 StubSurface，報告會全部是 0。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null || true
sleep 1
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null || true
rm -f "$OUT" "$JSON_OUT"

# 2) 清掉 shell 的代理：由 Finder 啟動時不會繼承，而代理會大幅扭曲 TTFB。
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

echo "==> 量測 ${SECONDS_TO_SAMPLE} 秒；站點："
echo "$SITES" | tr ',' '\n' | sed 's/^/    /'

# 3) 跑。`SCOPE_EXPORT_AFTER` 要比載入時間長，否則會匯出載入中的報告。
SCOPE_VISIT_SITES="$SITES" \
SCOPE_EXPORT_REPORT="$OUT" \
SCOPE_EXPORT_JSON="$JSON_OUT" \
SCOPE_EXPORT_AFTER="$SECONDS_TO_SAMPLE" \
SCOPE_EXPORT_QUIT=1 \
"$APP/Contents/MacOS/Scope" 2>&1 | grep -E '^\[report\]|^\[scope\]' || true

# 4) 驗：檔案存在、不是空殼、沒有本機路徑。
if [ ! -s "$OUT" ]; then
  echo "✗ 報告沒有產生（或空的）：${OUT}" >&2
  exit 1
fi

LEAKS=0
if grep -q "/Users/" "$OUT" "$JSON_OUT" 2>/dev/null; then
  echo "✗ 報告含本機路徑 —— 不應該交付" >&2
  grep -n "/Users/" "$OUT" | head -3 >&2
  LEAKS=1
fi
if grep -qE 'https?://[^ )|"]*\?' "$OUT" "$JSON_OUT" 2>/dev/null; then
  echo "✗ 報告含 query string —— 不應該交付" >&2
  grep -nE 'https?://[^ )|"]*\?' "$OUT" | head -3 >&2
  LEAKS=1
fi

TABS=$(grep -c '^| [0-9]' "$OUT" || true)
if [ "${TABS:-0}" -lt 2 ]; then
  echo "✗ 報告只有 ${TABS} 個分頁 —— 站點可能沒有載入（看 log 有沒有 exit 21）" >&2
  LEAKS=1
fi

if [ "$LEAKS" -ne 0 ]; then
  exit 1
fi

echo "==> OK：${OUT}（${TABS} 個分頁）"
echo "==>     ${JSON_OUT}"
