# 與 Chrome Task Manager 對照（M2 退出條件）

日期：2026-11-10　｜　方法：`docs/plans/M2.md` §8（先寫死，不是現在才挑）

## 結果

**記憶體判定：FAIL**（中位數 65.0%，門檻 20%；最大 87.8%，門檻 30%）

| 分頁 | Scope | Chrome | 差值 | 相對差距 |
|---|--:|--:|--:|--:|
| Example Domain | 36.5 MB | 19.7 MB | +16.8 MB | 85.3% |
| Web browser - Wikipedia | 75.3 MB | 58.7 MB | +16.6 MB | 28.3% |
| Welcome to Python.org | 57.2 MB | 36.4 MB | +20.8 MB | 57.1% |
| Hacker News | 38.5 MB | 20.5 MB | +18.0 MB | 87.8% |
| Swift Programming Language | 93.4 MB | 56.6 MB | +36.8 MB | 65.0% |

**CPU 判定：PASS**（只有 Swift 一行可比較：4.02% vs 3.7% ＝ 8.6%；
其餘 4 行兩邊都 < 1%，按 §8 的規矩視為「都閒置」，不計入相對差距）

## 前提驗證（H3）：Task Manager 的 Memory Footprint 就是 `phys_footprint`

對照方法建在一個假設上：兩邊量的是同一個量。用 Process ID 直接對：

| pid | 我們外部量（19:07） | Task Manager（19:12） | 差 |
|---|--:|--:|--:|
| 58906 | 39.4 MB | 39.4 MB | 0.0 |
| 58908 | 14.1 MB | 14.1 MB | 0.0 |
| 59019 | 58.5 MB | 58.7 MB | +0.2 |
| 59065 | 36.0 MB | 36.4 MB | +0.4 |
| 59110 | 20.3 MB | 20.5 MB | +0.2 |
| 58967 | 19.5 MB | 19.7 MB | +0.2 |
| 59145 | 63.3 MB | 56.6 MB | **−6.7** |

6 個 pid 的差異 ≤ 0.4MB（時間不同步造成的漂移）。**H3 成立。**

第 7 個（59145，Swift）差 6.7MB —— 那 5 分鐘內它 CPU 一直在 3.7%（有 JS 活動），
所以記憶體在動。不影響 H3 的結論。

外部量測工具：`scripts/chrome-processes.swift`（`proc_pid_rusage` 的 `ri_phys_footprint`，
與 Scope 的觀測層同一個 API）。

## 差距的形狀：不是「按比例膨脹」，是「固定偏移」

四個分頁的差距集中在 **+16.6 ～ +20.8MB**，只有 Swift 是 +36.8。
如果扣掉 ~16MB 的固定偏移：

| 分頁 | Scope − 16 | Chrome | 剩餘差距 |
|---|--:|--:|--:|
| Example Domain | 20.5 | 19.7 | +4% |
| Wikipedia | 59.3 | 58.7 | +1% |
| Python | 41.2 | 36.4 | +13% |
| Hacker News | 22.5 | 20.5 | +10% |
| Swift | 77.4 | 56.6 | **+37%** |

**前四頁的內容記憶體幾乎一樣（1–13%）。** 差距主要是每個 renderer 的固定成本，
不是「我們的頁面比較肥」。Swift 是例外，原因未定（見下）。

## 固定偏移在哪：`vmmap` 的證據

同一個網址（example.com）、同一刻，Scope 的 renderer 35.7MB vs Chrome 的 19.7MB。
`vmmap -summary` 的 DIRTY 分佈：

| region | Scope | Chrome | 差 |
|---|--:|--:|--:|
| Memory Tag 253（PartitionAlloc arena） | 7.3 MB | 1.3 MB | +6.0 |
| `__DATA_CONST` | 2.8 MB | 0.0 MB | +2.8 |
| Memory Tag 255 | 1.6 MB | 0.1 MB | +1.5 |
| `__DATA` | 1.8 MB | 0.4 MB | +1.4 |
| DefaultMallocZone | 0.5 MB | 0.0 MB | +0.5 |
| shared memory | 0.6 MB | 0.2 MB | +0.5 |

兩個合理解釋（都指向「CEF 的固有成本」，不是我們的 bug）：

1. **Chrome 的 framework 在 dyld shared cache 裡，CEF 的不在。** Chrome 的
   `__DATA_CONST` 幾乎是 0 DIRTY（唯讀頁與其他 Chrome 進程共享）；Scope 的
   2.8MB 是 private dirty。CEF 是 app bundle 內的獨立 341MB dylib，每個
   renderer 都要自己付這筆。這正是「固定偏移」的形狀。
2. **PartitionAlloc arena 大 6MB。** 沒有記憶體壓力信號時，renderer 不會 trim
   自己的 superpage。Chrome 有 Memory Saver／tab 節流會週期性施壓，CEF 沒有
   （那正是 M3 要做的事）。

## 追查：Swift 的 +36.8 是「量到峰值」而不是「真的貴」

M2 的數字有一個不公平：`report.sh` 只等 75 秒（載入後的活動狀態），
而 Chrome 那邊用家截圖時已經開了一段時間（穩定狀態）。所以做了一次時間序列：
同一刻每 30 秒量兩邊（Scope 的 swift.org renderer、Chrome 的 59145）。

| t（秒） | Chrome 59145 | Scope |
|--:|--:|--:|
| 0 | 50.8 | 93.2 |
| 30 | 50.9 | 94.1 |
| 60 | 50.9 | **71.1** |
| 120 | 50.9 | 72.3 |
| 180 | 50.9 | 74.6 |
| 270 | 50.9 | 77.3 |

三件事：

1. **93.4 是載入後的峰值。** 第 60 秒一次掉了 23MB（V8 GC／cache 清理）。
   所以 `report.sh` 的 75 秒取樣，量到的仍然是「未清理完」的狀態。
2. **但穩定之後仍然差 26.4MB**（77.3 vs 50.9，+52%）。「固定 16MB + 一小部分」
   的結論成立，比例要調。
3. **Scope 那條線在爬**（71.1 → 77.3，210 秒 +6.2MB ≈ 1.8MB/分鐘），
   Chrome 那條線 10 個樣本完全平。5 分鐘太短，分不出 cache 與泄漏，
   所以另跑 15 分鐘（見下）。

**判定標準寫壞了**：動手前寫的是「67±3 ＝ 活動狀態、90+ ＝ 真差異」，
實際落在 77.3（中間）。這是當日第三次把尺定得太粗 —— 前兩次是單次取樣
（分享選單）與 `standardShareMenuItem`（數到 0 個服務）。

### 15 分鐘（A2）：平台化了，不是泄漏

| t（秒） | Chrome | Scope | 註 |
|--:|--:|--:|---|
| 0 | 50.9 | 93.6 | 載入後峰值 |
| 30 | 50.9 | 94.8 | |
| 60 | 50.9 | **71.5** | 一次 GC／purge，−23.3 |
| 120 | 50.9 | 72.2 | |
| 180 | 50.9 | 74.5 | |
| 270 | 50.9 | 77.3 | |
| 330 | 50.9 | 77.5 | |
| 450 | 50.9 | 77.4 | |
| 570 | 50.9 | 77.4 | |
| 690 | 50.9 | 77.5 | |
| 810 | 50.9 | 77.7 | |
| 870 | 50.9 | **77.7** | |

**270 秒之後的 600 秒只升 0.4MB**（0.04 MB／分鐘，外推一小時 +2.4MB）。
所以不是泄漏，是「載入後填 cache → GC → 再填 → 平台」。

**我在 5 分鐘那次說「1.8MB／分鐘，可能泄漏」是錯的** —— 那是從曲線的上升段
外推。上升段不能外推，要等到平台。這是當日第四次量度錯誤
（前三次：單次取樣、`standardShareMenuItem` 數到 0 個服務、判定標準太粗）。

## 最終的公平數字（單一頁面，穩定對穩定）

| | Scope | Chrome | 差 |
|---|--:|--:|--:|
| swift.org，穩定後 | **77.7** | **50.9** | +26.8（**+52.7%**） |

而 M2 表上的 93.4 是**峰值**。所以 M2 那個 65% 有一部分是「量到峰值，
而 Chrome 量到穩定值」—— 這是我這邊的協定問題（`report.sh` 只等 75 秒）。

M2 的結論（FAIL）不變：即使全用穩定值，固定 16MB 對 19.7MB 的頁面
仍然是 +80%。但要給一個公平的數字，需要重測 5 頁的**穩定值**（約 10 分鐘，
5 個 tab 同時開、等 10 分鐘、一次量全部）。

## 判定與誠實邊界

- 按 §8 寫死的規則，**這一條未達成**。沒有調參數讓它變成 18%。
- 但「未達成」的內容要說清楚：**差距是每進程固定的 ~16MB，不是每頁按比例膨脹**。
  用百分比判定會令小分頁（19.7MB）永遠不可能合格 —— 一個 19.7MB 的頁面
  多 16MB 就是 +81%，即使絕對值只差 16MB。
- 若要真的把百分比壓到 20% 以內，需要做的不是改量法，而是**降低每 renderer
  的固定成本**（共享 framework 頁、對背景 tab 施加記憶體壓力）。前者是 CEF
  打包方式的問題，後者是 M3 的休眠。
- Swift 的 +36.8MB 未解釋。它在 Chrome 那邊 CPU 3.7%、在 Scope 那邊 4.02%，
  兩邊都有 JS 活動，所以可能只是「量到不同時刻的活動狀態」。要在同一刻量兩邊
  才有結論 —— 這需要人手（Chrome 那半邊不能自動化）。

##  reproducibility

```bash
./scripts/report.sh                       # Scope 半邊（75 秒、5 個固定站）
./scripts/compare-chrome.sh --init docs/reports/2026-11-10-observability.json
# 在 Chrome（乾淨 profile）開同樣 5 個站 → Window ▸ Task Manager → 讀兩欄
./scripts/compare-chrome.sh docs/reports/2026-11-10-observability-chrome-compare.csv
```
