#!/bin/bash
#
# C0 校準：兩把 CPU 尺（Scope／Chrome）先對一個**已知答案**。
#
# 用法：
#   ./scripts/calibrate.sh            # Scope 半邊：跑一次，印出讀數與判定
#   ./scripts/calibrate.sh --chrome   # Chrome 半邊：印出你要做的步驟與檔案路徑
#   ./scripts/calibrate.sh --file     # 只印出校準頁的 file:// URL（貼進網址欄用）
#
# 為什麼要有這一步：
#   我們的 CPU 是「單核百分比」（ri_user + ri_system 差分 ÷ 牆上時間），
#   Chrome Task Manager 的 CPU 欄也是單核百分比 —— 但「應該一樣」只是推測。
#   如果兩邊刻度差 10 倍，5 個站會全部顯示「差距 900%」，然後我會去追一個
#   不存在的歸因 bug。M2 已經吃過一次這種虧（代理令 TTFB 由 102ms 變 10120ms）。
#
# 協定（寫死，不看結果調）：
#   靜置 30 秒 → 取 60 個 1Hz 樣本的中位數。校準頁是固定 50ms 忙 / 50ms 閒，
#   所以兩邊都應該落在 40–60%。偏離 2 倍就停下來查，不進入正式量測。
set -euo pipefail

cd "$(dirname "$0")/.."

APP="build/Scope.app"
PAGE="$PWD/$APP/Contents/Resources/calibration.html"
SETTLE="${SCOPE_CAL_SETTLE:-30}"
SAMPLE="${SCOPE_CAL_SAMPLE:-60}"
DATE="$(date +%F)"
OUT="docs/reports/${DATE}-calibration.md"
JSON_OUT="docs/reports/${DATE}-calibration.json"
LOG="/tmp/scope-calibration.log"

if [ ! -f "$PAGE" ]; then
  echo "找不到校準頁：$PAGE —— 先跑 ./scripts/build-app.sh" >&2
  exit 1
fi

case "${1:-}" in
  --file)
    echo "file://$PAGE"
    exit 0
    ;;
  --chrome)
    cat <<TXT
Chrome 半邊（約 3 分鐘）：

1. 開 Chrome（正常雙擊）。
2. 開一個新 tab，貼上這一條：

   file://$PAGE

   ※ 一定要用檔案，不要用 http。兩邊讀同一個檔案，才有資格叫「同一個答案」。
3. 讓那個 tab 留在前景（背景 tab 的計時器會被節流，讀數會偏低）。
4. 等 30 秒。畫面上的大字應該顯示 50.x%（那是它自己算的實際佔空比）。
5. 選單「視窗 → 任務管理器」（Window ▸ Task Manager），找那一行，
   讀 CPU 欄。讀三次，相隔 20 秒，記下三個值。

判定：三個值都落在 40–60% → 刻度一致，可以做正式量測。
      偏離 2 倍 → 停，先查清楚（不要開始量 5 個站）。

把數字貼給我（或直接填進 CSV 的 # Calibration 備註行）。
TXT
    exit 0
    ;;
esac

if [ ! -x "$APP/Contents/MacOS/Scope" ]; then
  echo "找不到 $APP —— 先跑 ./scripts/build-app.sh" >&2
  exit 1
fi

# 收掉舊實例並清單例鎖。沒清的話 CefInitialize 會回 false，
# app 靜靜退回 StubSurface —— 那一輪的數字是「殼層的」不是「引擎的」。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null || true
sleep 1
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null || true
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT" "$JSON_OUT" "$LOG"

# 代理會令所有網路量測失真（M2 C2 的教訓）。校準頁是 file://，不受影響，
# 但同一個進程裡的另一個 tab 是 newtab，也一樣。保持環境一致。
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

AFTER=$((SETTLE + SAMPLE + 6))
echo "==> 校準：靜置 ${SETTLE}s、取樣 ${SAMPLE}s（匯出於啟動後 ${AFTER}s）"
echo "==> 頁面：file://$PAGE"

SCOPE_VISIT_SITES="file://$PAGE" \
SCOPE_EXPORT_REPORT="$OUT" \
SCOPE_EXPORT_JSON="$JSON_OUT" \
SCOPE_EXPORT_AFTER="$AFTER" \
SCOPE_EXPORT_QUIT=1 \
"$APP/Contents/MacOS/Scope" > "$LOG" 2>&1 || true

if [ ! -s "$JSON_OUT" ]; then
  echo "✗ 沒有匯出報告（log 在 $LOG）" >&2
  tail -20 "$LOG" >&2
  exit 1
fi

python3 - "$JSON_OUT" <<'PY'
import json, sys

path = sys.argv[1]
document = json.load(open(path))

print()
print("| 分頁 | cpu 中位數 | 樣本 | 行程 | 記憶體 |")
print("|---|--:|--:|--:|--:|")
rows = []
for tab in document["tabs"]:
    cpu = tab.get("cpuMedian60s")
    samples = tab.get("cpuSamples") or 0
    print("| %s | %s | %d | %d | %.1f MB |" % (
        tab["title"], "—" if cpu is None else "%.2f%%" % cpu, samples,
        tab.get("processCount") or 0,
        (tab.get("footprintBytes") or 0) / 1048576))
    if cpu is not None and samples >= 10:
        rows.append((tab["title"], cpu))

print()
if not rows:
    print("✗ 沒有任何分頁有足夠樣本（≥10）—— 取樣沒有跑起來，這一輪不能用")
    sys.exit(1)

# 取最大值而不是「校準分頁那一行」：newtab.html 與校準頁都是 file:，
# Chromium 有可能把它們放進同一個 renderer。那時負載會落在其中一行，
# 另一行是 0。這個情況不影響「CPU 刻度是否一致」，但會令「看第一行」判錯。
title, cpu = max(rows, key=lambda row: row[1])
print("最大讀數：%s = %.2f%%（期望 50%%，容許 40–60%%）" % (title, cpu))

if 40.0 <= cpu <= 60.0:
    print("判定：PASS —— 刻度一致，可以進入正式量測")
    sys.exit(0)
print("判定：FAIL —— 偏離已知答案。先查清楚原因，**不要**開始量 5 個站")
print("      （若讀數接近 0%%，多半是行程退回 StubSurface，或頁面被背景節流）")
sys.exit(1)
PY
