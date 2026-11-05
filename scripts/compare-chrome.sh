#!/bin/bash
#
# 與 Chrome Task Manager 對照（M2 C4 的退出條件）。
#
# 用法：
#   ./scripts/compare-chrome.sh --init docs/reports/2026-11-04-observability.json
#       → 由我們的報告產生一份工作表（Scope 那一半已經填好）
#   ./scripts/compare-chrome.sh docs/reports/2026-11-04-chrome-compare.csv
#       → 讀你填好的工作表，算差距，印出 PASS／FAIL
#
# 為什麼要人手工讀 Chrome 的數字：
#   在自動化環境裡啟動 Chrome，它的 renderer sandbox 起不來
#   （`Failed to initialize sandbox. Operation not permitted`），
#   所以由程式代讀是做不到的。計劃 §8 本來就寫了這一步需要人。
#
# 方法（計劃 §8 預先寫死，不是現在才挑）：
#   5 個不同 site、一 tab 一 site；靜置 30 秒；各取 60 秒中位數；
#   每行 |Scope − Chrome| / Chrome；判定：中位數 ≤ 20% 且最大單項 ≤ 30%。
#   兩邊都用單核百分比，不除以核數。
set -euo pipefail

cd "$(dirname "$0")/.."

if [ "${1:-}" = "--init" ]; then
  REPORT="${2:?用法: compare-chrome.sh --init <observability.json>}"
  OUT="${REPORT%.json}-chrome-compare.csv"
  python3 - "$REPORT" "$OUT" <<'PY'
import json, sys

report_path, out_path = sys.argv[1], sys.argv[2]
document = json.load(open(report_path))

rows = []
for tab in document["tabs"]:
    network = tab.get("network")
    origins = network["origins"] if isinstance(network, dict) else []
    # 內部頁（新分頁的 file://）不參與對照：Chrome 那邊沒有對應的東西，
    # 而它的記憶體是我們自己的 HTML，與「瀏覽器效率」無關。
    if origins and all(origin["origin"].startswith("file:") for origin in origins):
        continue
    if tab["footprintBytes"] is None:
        continue
    rows.append(tab)

with open(out_path, "w") as handle:
    handle.write("site,scope_mb,chrome_mb,scope_cpu,chrome_cpu\n")
    for tab in rows:
        mb = tab["footprintBytes"] / 1048576
        cpu = tab["cpuMedian60s"]
        handle.write("%s,%.1f,,%s,\n" % (
            tab["title"].replace(",", " "),
            mb,
            "" if cpu is None else "%.2f" % cpu,
        ))

print("工作表：%s（%d 行）" % (out_path, len(rows)))
print("下一步：在 Chrome 用同一批網址開 5 個 tab（乾淨 profile），")
print("        選單 Window ▸ Task Manager（Shift+Esc 在 macOS 不一定有效），")
print("        讀 Memory footprint 與 CPU 兩欄，填進 CSV 的空格。")
print("        靜置 30 秒才讀；兩邊盡量同一刻。")
PY
  exit 0
fi

CSV="${1:?用法: compare-chrome.sh <工作表.csv> 或 --init <報告.json>}"

python3 - "$CSV" <<'PY'
import csv, statistics, sys

path = sys.argv[1]
rows = []
notes = []
with open(path) as handle:
    for raw in csv.DictReader(handle):
        site = (raw.get("site") or "").strip()
        if not site:
            continue
        # `#` 開頭 = 備註行（例如 GPU 行程）。只印出來，不參與計算。
        # 為什麼需要：GPU 的記憶體在我們這邊不歸屬任何 tab，在 Chrome 那邊
        # 可能算進 tab。要有地方放這個數字來排除「假設 A」，但它不是一個分頁，
        # 不能拉低中位數。
        if site.startswith("#"):
            notes.append({
                "site": site,
                "scope_mb": (raw.get("scope_mb") or "").strip(),
                "chrome_mb": (raw.get("chrome_mb") or "").strip(),
                "scope_cpu": (raw.get("scope_cpu") or "").strip(),
                "chrome_cpu": (raw.get("chrome_cpu") or "").strip(),
            })
            continue
        try:
            scope_mb = float(raw["scope_mb"])
        except (KeyError, TypeError, ValueError):
            print("✗ %s：scope_mb 不是數字" % site)
            sys.exit(2)
        chrome_mb_raw = (raw.get("chrome_mb") or "").strip()
        if not chrome_mb_raw:
            print("✗ %s：chrome_mb 仍然是空的 —— 先讀 Chrome Task Manager" % site)
            sys.exit(2)
        chrome_mb = float(chrome_mb_raw)
        if chrome_mb <= 0:
            print("✗ %s：chrome_mb = %s（Chrome 那欄是 0 或負數，多半是讀錯行）" % (site, chrome_mb))
            sys.exit(2)
        cpu = []
        for key in ("scope_cpu", "chrome_cpu"):
            value = (raw.get(key) or "").strip()
            cpu.append(float(value) if value else None)
        rows.append({"site": site, "scope_mb": scope_mb, "chrome_mb": chrome_mb,
                     "scope_cpu": cpu[0], "chrome_cpu": cpu[1]})

if len(rows) < 5:
    print("✗ 只有 %d 行；方法寫死 5 個不同 site（少於 5 行的中位數沒有意義）" % len(rows))
    sys.exit(2)

print("| 分頁 | Scope | Chrome | 差值 | 相對差距 |")
print("|---|--:|--:|--:|--:|")
memory_diffs = []
for row in rows:
    diff = abs(row["scope_mb"] - row["chrome_mb"]) / row["chrome_mb"]
    memory_diffs.append(diff)
    print("| %s | %.1f MB | %.1f MB | %+.1f MB | %.1f%% |" % (
        row["site"], row["scope_mb"], row["chrome_mb"],
        row["scope_mb"] - row["chrome_mb"], diff * 100))

median = statistics.median(memory_diffs)
worst = max(memory_diffs)
print()
print("記憶體：中位數 %.1f%%、最大 %.1f%%（判定：中位 ≤ 20%%、最大 ≤ 30%%）"
      % (median * 100, worst * 100))
passed = median <= 0.20 and worst <= 0.30
print("記憶體判定：%s" % ("PASS" if passed else "FAIL"))

# CPU：兩邊都接近 0 的時候，相對差距會爆掉（0.1% vs 0.05% 是 100%），
# 而那個差距與瀏覽器好壞無關。所以「兩邊都 < 1%」視為「都閒置」，
# 不計入相對差距，但要在輸出裡講清楚有幾行是這樣被處理的。
cpu_diffs = []
idle = 0
for row in rows:
    if row["scope_cpu"] is None or row["chrome_cpu"] is None:
        continue
    if row["scope_cpu"] < 1.0 and row["chrome_cpu"] < 1.0:
        idle += 1
        continue
    if row["chrome_cpu"] <= 0:
        continue
    cpu_diffs.append(abs(row["scope_cpu"] - row["chrome_cpu"]) / row["chrome_cpu"])

print()
if cpu_diffs:
    cpu_median = statistics.median(cpu_diffs)
    cpu_worst = max(cpu_diffs)
    print("CPU：中位數 %.1f%%、最大 %.1f%%（%d 行可比較；%d 行兩邊都 < 1%%，視為閒置不計）"
          % (cpu_median * 100, cpu_worst * 100, len(cpu_diffs), idle))
    cpu_passed = cpu_median <= 0.20 and cpu_worst <= 0.30
    print("CPU 判定：%s" % ("PASS" if cpu_passed else "FAIL"))
else:
    print("CPU：全部 %d 行兩邊都 < 1%% —— 沒有可比較的樣本" % idle)
    cpu_passed = None

print()
if passed and (cpu_passed is None or cpu_passed):
    print("總判定：PASS")
elif passed and cpu_passed is False:
    print("總判定：記憶體 PASS、CPU FAIL")
else:
    print("總判定：FAIL —— 按計劃 §8，先寫「為什麼差」，不要調參數讓它變小。")

if notes:
    print()
    print("備註行（不參與判定）：")
    for note in notes:
        print("  %s → Scope %s MB / Chrome %s MB，CPU %s / %s"
              % (note["site"], note["scope_mb"] or "—", note["chrome_mb"] or "—",
                 note["scope_cpu"] or "—", note["chrome_cpu"] or "—"))
    print("  ※ GPU 在我們這邊不歸屬任何 tab。若兩邊差很遠，先排除「Chrome 把 GPU")
    print("    算進 tab」這個假設（計劃 C0.4 假設 A），不要急著改歸因。")

sys.exit(0 if passed else 1)
PY
