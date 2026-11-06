#!/bin/bash
#
# 觀測層的 A/B：同一個 soak，只差 `SCOPE_OBS_OFF` 一個開關。
#
# 為什麼要這樣量：H2 假設「1Hz 取樣 + 每請求記帳」對瀏覽的影響量不到
# （< 1% CPU）。要驗它，唯一的辦法是有一個**真的關掉觀測層**的對照組。
# 拿今天的數字去比 M1 的基線不算 —— 那兩者相隔幾天，CEF 版本、網站內容、
# 機器狀態都不同，量到的差異不能歸給觀測層。
#
# 用法：
#   ./scripts/soak-ab.sh          # 每邊 5 分鐘（預設）
#   ./scripts/soak-ab.sh 10       # 每邊 10 分鐘（更穩，但要 20 分鐘）
#
# 判定（**先寫死，才量**）：
#   |中位 CPU 差| ≤ 1.5 個百分點  → PASS
#     1.5 = H2 的 1% 預算 + 0.5pp 量測噪音餘裕。
#     差距 < 0.3pp 會另外標「不可區分」—— 那是比「剛好合格」更強的結論，
#     不應該被當成同一個結果。
#   任一邊 soak 本身 FAIL、或兩邊條件不一致 → 整輪 FAIL
#     （條件不一致 = 這個對照沒有意義，不是「差距小」）
#
set -uo pipefail

# C4 之後，app 啟動會讀／寫使用者的預設會話。量測與診斷要由**固定狀態**
# 開始（否則上一次跑剩的分頁會改變 renderer 數與啟動時間），而且測試分頁
# 不應該寫進日常使用的會話。這裡完全關掉它（連資料庫都不開）。
export SCOPE_SESSION_OFF=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
MINUTES="${1:-5}"
DIR=/tmp/scope-soak

# 兩種模式，量的是兩個不同的問題：
#
#   soak（預設）  10 個真實網站連續跑 —— 「觀測層會不會令瀏覽變慢」的整體答案，
#                 但**噪音大**：每次載入的廣告與 iframe 都不同，兩臂的 renderer
#                 數目可以差一個（實測 19 vs 18），那一個進程本身就要 CPU。
#                 同條件校準顯示噪音下限約 1.3pp。
#   idle         一個空白分頁、不碰網絡 —— 內容固定，兩臂唯一分別是觀測層。
#                 這是唯一能把「觀測層的成本」從「網頁的成本」分出來的量法。
#
# 用法：`MODE=idle ./scripts/soak-ab.sh`（每邊 60 秒）
MODE="${MODE:-soak}"
IDLE_SECONDS="${IDLE_SECONDS:-60}"
if [[ "$MODE" == "idle" ]]; then
  # H2 的原話就是 < 1% CPU，所以預算直接用 1.0pp，不加噪音餘裕。
  # 閒置時觀測層是主導項，這個量法解析度足夠（見 §12 的校準）。
  BUDGET="${BUDGET:-1.0}"
  ON_REPORT="$DIR/idle-on.txt"
  OFF_REPORT="$DIR/idle-off.txt"
else
  BUDGET="${BUDGET:-1.5}"
  ON_REPORT="$DIR/ab-on.txt"
  OFF_REPORT="$DIR/ab-off.txt"
fi

# 校準模式（`SOAK_AB_CONTROL=1`）：兩臂**條件相同**（都是觀測層開）。
#
# 為什麼要有它：這個方法量的是「兩次獨立 soak 的整機 CPU 中位數差」。那個差
# 有多少是觀測層、多少是「先跑的那一臂比較冷」（磁碟快取、DNS、JIT、Spotlight）
# —— 只有跑一次同條件的對照才知道。第一次跑 A/B 得到 +8.2pp，而取樣成本實測
# 只有 0.24% 一個核心，兩者相差 30 倍，所以必須先量噪音才判斷。
if [[ "${SOAK_AB_CONTROL:-}" == "1" ]]; then
  ON_REPORT="$DIR/control-1.txt"
  OFF_REPORT="$DIR/control-2.txt"
  ARM_B_OFF=0
  ARM_B_LABEL="開（校準）"
else
  ARM_B_OFF=1
  ARM_B_LABEL="關"
fi

if [[ ! -x "$APP" ]]; then
  echo "error: 找不到 ${APP}（先跑 ./scripts/build-app.sh）" >&2
  exit 1
fi

mkdir -p "$DIR"

run_arm() {
  local label="$1" report="$2" off="$3"
  echo ""
  if [[ "$MODE" == "idle" ]]; then
    echo "== ${label}：${IDLE_SECONDS} 秒 =="
  else
    echo "== ${label}：${MINUTES} 分鐘 =="
  fi
  pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
  sleep 1
  # SingletonLock 殘留會令 CefInitialize 回 false，app 靜靜退回 StubSurface
  # —— 那時 soak 照樣跑完，但量到的是一個空殼（2026-11-01 踩過）。
  rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null
  rm -f "$report"

  if [[ "$MODE" == "idle" ]]; then
    if [[ "$off" == "1" ]]; then
      SCOPE_OBS_OFF=1 SCOPE_IDLE_PROBE="$IDLE_SECONDS" SCOPE_SOAK_REPORT="$report" \
        caffeinate -dims "$APP" >/dev/null 2>&1
      return $?
    fi
    SCOPE_IDLE_PROBE="$IDLE_SECONDS" SCOPE_SOAK_REPORT="$report" \
      caffeinate -dims "$APP" >/dev/null 2>&1
    return $?
  fi

  if [[ "$off" == "1" ]]; then
    SCOPE_OBS_OFF=1 SCOPE_SOAK_MINUTES="$MINUTES" SCOPE_SOAK_REPORT="$report" \
      caffeinate -dims "$APP" >/dev/null 2>&1
    return $?
  fi
  SCOPE_SOAK_MINUTES="$MINUTES" SCOPE_SOAK_REPORT="$report" \
    caffeinate -dims "$APP" >/dev/null 2>&1
}

extract() {
  # $1 = 報告檔, $2 = 欄名（median／mean／max／samples）
  grep '^AB cpu ' "$1" 2>/dev/null | sed -E "s/.*$2=([0-9.]+).*/\1/" | head -1
}

if [[ "$MODE" == "idle" ]]; then
  echo "== 觀測層 A/B（閒置探針：每邊 ${IDLE_SECONDS} 秒、1 個空白分頁）=="
else
  echo "== 觀測層 A/B（每邊 ${MINUTES} 分鐘，10 個真實網站）=="
fi
if [[ "$MODE" == "idle" ]]; then
  echo "   預算：|中位 CPU 差| ≤ ${BUDGET} 個百分點（H2 的 < 1% 原值，不加餘裕）"
else
  if [[ "$MODE" == "idle" ]]; then
  echo "   預算：|中位 CPU 差| ≤ ${BUDGET} 個百分點（H2 的 < 1% 原值，不加餘裕）"
else
  echo "   預算：|中位 CPU 差| ≤ ${BUDGET} 個百分點（H2 的 1% + 0.5pp 噪音餘裕）"
fi
fi

# `SKIP_RUN=1`：不重跑，直接判讀現有的兩份報告。
#
# 它有兩個用途，兩個都是真的：
#   1. 兩天後想用同一套標準重新判讀，不必再花 20 分鐘。
#   2. **驗這個腳本本身**：餵它兩份差距很大的假報告，它必須判 FAIL。
#      少了這條路，這個腳本只能永遠印 PASS，而我沒有辦法知道。
if [[ "${SKIP_RUN:-}" == "1" ]]; then
  echo ""
  echo "== 跳過量測，判讀現有報告 =="
  echo "   A：$ON_REPORT"
  echo "   B：$OFF_REPORT"
  on_code=0
  off_code=0
else
  run_arm "A · 觀測層開" "$ON_REPORT" 0
  on_code=$?
  run_arm "B · 觀測層${ARM_B_LABEL}" "$OFF_REPORT" "$ARM_B_OFF"
  off_code=$?
fi
echo ""
echo "== 結果 =="

fail=0
for pair in "A:$ON_REPORT:$on_code" "B:$OFF_REPORT:$off_code"; do
  label="${pair%%:*}"; rest="${pair#*:}"; report="${rest%%:*}"; code="${rest##*:}"
  if [[ ! -f "$report" ]]; then
    echo "  ❌ ${label}：沒有報告檔（${report}）"
    fail=1
    continue
  fi
  verdict="$(grep '^結果：' "$report" | head -1)"
  echo "  ${label}：${verdict}  退出碼 ${code}"
  if [[ "$verdict" != *PASS* ]]; then
    fail=1
  fi
done

# 開關真的有生效嗎？——沒有這一步，兩邊可能都是「開」，
# 而我會把「0 差距」寫成「觀測層免費」。
if [[ "${SOAK_AB_CONTROL:-}" == "1" ]]; then
  echo "  （校準模式：兩臂條件相同，跳過開關檢查）"
elif grep -q '^AB obs on' "$ON_REPORT" 2>/dev/null && grep -q '^AB obs off' "$OFF_REPORT" 2>/dev/null; then
  echo "  ✅ 開關真的生效（A 有 obs on，B 有 obs off）"
else
  echo "  ❌ 開關沒有生效 —— 兩邊條件相同，這個對照沒有意義"
  fail=1
fi

on_med="$(extract "$ON_REPORT" median)";   on_mean="$(extract "$ON_REPORT" mean)"
on_max="$(extract "$ON_REPORT" max)";      on_n="$(extract "$ON_REPORT" samples)"
off_med="$(extract "$OFF_REPORT" median)"; off_mean="$(extract "$OFF_REPORT" mean)"
off_max="$(extract "$OFF_REPORT" max)";    off_n="$(extract "$OFF_REPORT" samples)"

echo ""
printf "  %-10s %10s %10s %10s %8s\n" "" "中位" "平均" "最大" "樣本"
printf "  %-12s %8s %8s %8s %6s\n" "觀測層開" "${on_med}%" "${on_mean}%" "${on_max}%" "$on_n"
printf "  %-12s %8s %8s %8s %6s\n" "觀測層${ARM_B_LABEL}" "${off_med}%" "${off_mean}%" "${off_max}%" "$off_n"

obs_line="$(grep '^AB obs on' "$ON_REPORT" 2>/dev/null | head -1)"
if [[ -n "$obs_line" ]]; then
  echo "  （A 的取樣成本：$(echo "$obs_line" | sed -E 's/^AB obs on //')）"
fi

delta_med="$(python3 -c "print(f'{float('${on_med}') - float('${off_med}'):+.2f}')" 2>/dev/null)"
delta_mean="$(python3 -c "print(f'{float('${on_mean}') - float('${off_mean}'):+.2f}')" 2>/dev/null)"
echo ""
echo "  → 中位差 ${delta_med:-?}pp、平均差 ${delta_mean:-?}pp"

if [[ "${SOAK_AB_CONTROL:-}" == "1" ]]; then
  python3 - "$delta_med" "$delta_mean" "$BUDGET" <<'EOF'
import sys
worst = max(abs(float(sys.argv[1])), abs(float(sys.argv[2])))
budget = float(sys.argv[3])
print()
print(f"  校準結果：兩臂條件相同，方法報 {worst:.2f}pp 的差距")
print(f"  這就是這個量測方法的噪音下限（預算是 {budget}pp）")
print()
if worst >= budget:
    print("  → 方法解析度不足：比噪音更小的差異，這個方法看不出來。")
    print("    要驗 H2 只能用直接量測（取樣與聚合自己花掉多少時間），")
    print("    不能用兩次 soak 的整機 CPU 相減。")
else:
    print("  → 噪音小於預算：A/B 的差值可以採信。")
EOF
  exit 0
fi

if [[ "$fail" -ne 0 ]]; then
  echo ""
  echo "  結果：FAIL（條件不成立，差距數字不可用）"
  exit 1
fi

python3 - "$delta_med" "$delta_mean" "$BUDGET" <<'PY'
import sys
median_delta = float(sys.argv[1])
mean_delta = float(sys.argv[2])
budget = float(sys.argv[3])
worst = max(abs(median_delta), abs(mean_delta))
print()
if worst <= 0.3:
    print(f"  結果：PASS（差 {worst:.2f}pp，小於量測噪音 —— 觀測層的成本不可區分）")
elif worst <= budget:
    print(f"  結果：PASS（差 {worst:.2f}pp ≤ {budget}pp）")
else:
    print(f"  結果：FAIL（差 {worst:.2f}pp > {budget}pp —— 觀測層真的在拖慢）")
    sys.exit(1)
PY
