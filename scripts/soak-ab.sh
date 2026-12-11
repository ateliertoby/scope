#!/bin/bash
# 觀測層的 A/B：同一個 soak，只差 `SCOPE_OBS_OFF` 一個開關。
# 用法： ./scripts/soak-ab.sh [每邊分鐘數]    # 預設 5；`MODE=idle` 改為閒置模式（每邊 60 秒）
# 判定：|中位 CPU 差| 在預算內 → PASS；任一邊 soak FAIL 或兩邊條件不一致 → 整輪 FAIL。
set -uo pipefail

# 由固定狀態開始，也不把測試分頁寫進使用者的會話。
export SCOPE_SESSION_OFF=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
MINUTES="${1:-5}"
DIR=/tmp/scope-soak

# soak（預設）：10 個真實網站，答整體影響，但每次載入的內容不同，噪音大。
# idle：一個空白分頁、不碰網絡，唯一能分出觀測層本身成本的量法。
MODE="${MODE:-soak}"
IDLE_SECONDS="${IDLE_SECONDS:-60}"
if [[ "$MODE" == "idle" ]]; then
  # 閒置時噪音小，預算直接用 1.0pp，不加餘裕。
  BUDGET="${BUDGET:-1.0}"
  ON_REPORT="$DIR/idle-on.txt"
  OFF_REPORT="$DIR/idle-off.txt"
else
  BUDGET="${BUDGET:-1.5}"
  ON_REPORT="$DIR/ab-on.txt"
  OFF_REPORT="$DIR/ab-off.txt"
fi

# 校準模式（`SOAK_AB_CONTROL=1`）：兩臂都開觀測層，用來量這個方法本身的噪音。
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
  # 殘留的 Singleton 會令 app 靜靜退回 StubSurface，soak 會量到空殼。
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

# `SKIP_RUN=1`：不重跑，直接判讀現有的兩份報告；也可以餵假報告，驗這個腳本會判 FAIL。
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

# 先確認開關真的有生效，否則兩邊可能都是「開」。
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
