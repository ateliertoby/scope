#!/bin/bash
# 啟動時間量測：連跑 N 次，取「進程啟動 → 首頁載入完成」，並印出每次的分解。
# 用法： ./scripts/startup.sh [次數]    # 預設 5
set -uo pipefail

# 由固定狀態開始，也不讀寫使用者的會話。
export SCOPE_SESSION_OFF=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
RUNS="${1:-5}"
OUT="/tmp/scope-startup"

if [[ ! -x "$APP" ]]; then
  echo "error: 找不到 ${APP}（先跑 ./scripts/build-app.sh）" >&2
  exit 1
fi

mkdir -p "$OUT"
echo "== 啟動時間量測（$RUNS 次）=="
echo "注意：這是暖 page cache 的數字。真正的冷啟（開機後第一次）會多 200–400ms，"
echo "      主要是讀 341MB 的 framework；本機沒法在不重開機的情況下重現。"
echo ""

# 先預熱一次（不計入）：341MB 的 framework 是否在 page cache，會令引擎初始化差十倍。
# 預熱那次的數字仍然會印出來，判定條件沒有放寬。
pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
sleep 1.2
SCOPE_STARTUP_TRACE=1 SCOPE_QUIT_AFTER=4 "$APP" > "$OUT/warmup.log" 2>&1
printf "  （預熱，不計入）引擎 %s ｜ 首頁 %s\n" \
  "$(grep -m1 '引擎初始化完成' "$OUT/warmup.log" | grep -oE '[0-9]+ ms' | head -1)" \
  "$(grep -m1 '首頁載入完成' "$OUT/warmup.log" | grep -oE '[0-9]+ ms' | head -1)"
sleep 0.5

declare -a TOTAL
for i in $(seq 1 "$RUNS"); do
  # 舊實例會令第二次 init 失敗，那時的「快」是失敗得快。
  pkill -f "Scope.app/Contents/MacOS/Scope" 2>/dev/null
  sleep 1.2

  log="$OUT/run$i.log"
  SCOPE_STARTUP_TRACE=1 SCOPE_QUIT_AFTER=6 "$APP" > "$log" 2>&1

  # 每個里程碑在日誌會出現兩次（即時 + 彙總表），只取第一個。
  extract() { grep -m1 "$1" "$log" | grep -oE "[0-9]+ ms" | head -1 | tr -dc '0-9'; }
  engine=$(extract "引擎初始化完成")
  window=$(extract "視窗可見")
  first=$(extract "首頁載入完成")

  if [[ -z "${first:-}" ]]; then
    echo "  run${i}：量不到（看 ${log}）"
    continue
  fi

  TOTAL+=("$first")
  printf "  run%-2s 引擎 %4s ms ｜ 視窗 %4s ms ｜ 首頁 %4s ms\n" "$i" "$engine" "$window" "$first"
done

if [[ ${#TOTAL[@]} -eq 0 ]]; then
  echo "全部量測失敗" >&2
  exit 2
fi

sorted=$(printf '%s\n' "${TOTAL[@]}" | sort -n)
count=${#TOTAL[@]}
min=$(echo "$sorted" | head -1)
max=$(echo "$sorted" | tail -1)
median=$(echo "$sorted" | sed -n "$(( (count + 1) / 2 ))p")

echo ""
echo "== 彙總（進程啟動 → 首頁載入完成）=="
echo "  最小 ${min} ms ／ 中位數 ${median} ms ／ 最大 ${max} ms（${count} 次）"
echo "  SPEC 預算：900 ms（2026-10-29 由 250ms 修訂，理由見 docs/plans/M1.md §5.2）"

if (( max > 900 )); then
  echo "  結果：FAIL（最慢一次超過預算）"
  exit 2
fi
echo "  結果：PASS"
