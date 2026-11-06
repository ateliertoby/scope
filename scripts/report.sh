#!/bin/bash
#
# 產生一份真實的用量報告（M2 C4 的產物）。
#
# 用法：
#   ./scripts/report.sh                        # 5 個固定站，寫到 docs/reports/
#   ./scripts/report.sh /tmp/my.md             # 指定輸出路徑（.md 或 .json）
#   SCOPE_REPORT_SITES="https://a,https://b" ./scripts/report.sh
#   SCOPE_REPORT_SECONDS=120 ./scripts/report.sh    # 量久一點（預設 75 秒）
#
# 為什麼需要一支腳本而不是手按 ⌘⇧S：
#   手按的話，每次量的網站、等待時間、有沒有先清快取都不一樣，於是兩份報告
#   不能比。這一支把那些全部寫死，報告之間才有可比性。
set -euo pipefail

# C4 之後，app 啟動會讀／寫使用者的預設會話。量測與診斷要由**固定狀態**
# 開始（否則上一次跑剩的分頁會改變 renderer 數與啟動時間），而且測試分頁
# 不應該寫進日常使用的會話。這裡完全關掉它（連資料庫都不開）。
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

# 1) 收掉舊實例並清單例鎖。
#    沒清的話 CefInitialize 會回 false，app 靜靜退回 StubSurface，
#    報告會是一份「有格式、全 0」的檔案（C4 之前就是這樣被騙過一次）。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null || true
sleep 1
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null || true
rm -f "$OUT" "$JSON_OUT"

# 2) 清掉 shell 的代理環境變數。
#    真實使用時 app 由 Finder 啟動，不會繼承這些；由腳本啟動會。
#    實測同一個主文件的 TTFB：經代理 10120ms、直連 102ms。
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

echo "==> 量測 ${SECONDS_TO_SAMPLE} 秒；站點："
echo "$SITES" | tr ',' '\n' | sed 's/^/    /'

# 3) 跑。`SCOPE_EXPORT_AFTER` 要比載入時間長，否則匯出的是一份載入中的報告。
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
