# Scope 用量報告

| 項目 | 值 |
|---|---|
| 產生時間 | 2026-11-04 18:57:27 +0800 |
| 引擎 | CEF 156.0.14+g4fa4ab5+chromium-156.0.8078.48 |
| 取樣 | 1 Hz，累計 63.0 秒（64 個樣本） |
| 觀測級別 | L1 取樣 —— 1Hz 進程與網路 |
| 歸因一致 | 是（已歸因 2.1 MB + 未歸屬 0 B = 總量 2.1 MB） |
| renderer 記憶體 | 全部 340.0 MB（已歸因 314.7 MB + 未歸屬 25.3 MB） |

> `—` 代表**量不到**（握手未完成或 renderer 已死），不是 0。
> 狀態 `ok` = 有新鮮樣本；`pending` = 還沒有樣本；`stale` = 曾經有、現在沒有。
> 網址一律去掉 query 與 fragment（報告會離開這部機器）。

## 分頁（6 個）

| # | 分頁 | CPU | 記憶體 | 網路 | 請求 | 第三方 | 狀態 |
|--:|---|--:|--:|--:|--:|--:|---|
| 1 | 新分頁 | 0.0% | 34.3 MB | 2.1 KB | 1 | 0.0% | ok |
| 2 | Example Domain | 0.0% | 35.9 MB | 1.7 KB | 2 | 0.0% | ok |
| 3 | Web browser - Wikipedia | 0.0% | 78.2 MB | 302.3 KB | 33 | 21.9% | ok |
| 4 | Welcome to Python.org | 0.1% | 57.1 MB | 456.9 KB | 30 | 23.6% | ok |
| 5 | Hacker News | 0.0% | 38.4 MB | 9.7 KB | 6 | 0.0% | ok |
| 6 | Swift Programming Language | 4.2% | 70.8 MB | 1.4 MB | 30 | 5.8% | ok |
| | **合計** | | 314.7 MB | 2.1 MB | 102 | 11.7% | |

### 60 秒中位數（對照用）

| # | 分頁 | CPU 中位數 | 樣本 | 瞬時 |
|--:|---|--:|--:|--:|
| 1 | 新分頁 | 0.00% | 60 | 0.0% |
| 2 | Example Domain | 0.00% | 60 | 0.0% |
| 3 | Web browser - Wikipedia | 0.00% | 60 | 0.0% |
| 4 | Welcome to Python.org | 0.04% | 60 | 0.1% |
| 5 | Hacker News | 0.00% | 60 | 0.0% |
| 6 | Swift Programming Language | 4.28% | 60 | 4.2% |

> 用中位數而不是瞬時值：瞬時值會被「剛載入完」與「剛好在 GC」支配。樣本少於 10 個的分頁不列出（5 個樣本的中位數只是其中一個值）。

### 按類型

| 類型 | bytes | 佔比 |
|---|---:|--:|
| image | 930.4 KB | 42.5% |
| other | 409.5 KB | 18.7% |
| script | 363.4 KB | 16.6% |
| css | 228.1 KB | 10.4% |
| font | 136.4 KB | 6.2% |
| document | 119.2 KB | 5.4% |
| xhr | 2.6 KB | 0.1% |

## 未歸因（不屬於任何分頁）

| 進程 | 記憶體 |
|---|--:|
| 未歸屬 renderer（1 個：31721） | 25.3 MB |
| GPU | 338.7 MB |
| network | 25.2 MB |
| storage | 21.2 MB |
| browser（Scope 自己） | 108.9 MB |

> tab 的記憶體不等於全部記憶體：GPU 與 browser 自己也在吃，而它們與「哪一個網頁」無關。

## 每個分頁的來源

### 1. 新分頁

| 來源 | bytes | 請求 | 第三方 |
|---|--:|--:|:-:|
| file: | 2.1 KB | 1 | 否 |
| **小計** | **2.1 KB** | 1 | 0.0% |

### 2. Example Domain

| 來源 | bytes | 請求 | 第三方 |
|---|--:|--:|:-:|
| https://example.com | 1.7 KB | 2 | 否 |
| **小計** | **1.7 KB** | 2 | 0.0% |

### 3. Web browser - Wikipedia

| 來源 | bytes | 請求 | 第三方 |
|---|--:|--:|:-:|
| https://en.wikipedia.org | 236.1 KB | 28 | 否 |
| https://thumb.wikimedia.org | 65.7 KB | 3 | 是 |
| https://upload.wikimedia.org | 590 B | 2 | 是 |
| **小計** | **302.3 KB** | 33 | 21.9% |

### 4. Welcome to Python.org

| 來源 | bytes | 請求 | 第三方 |
|---|--:|--:|:-:|
| https://www.python.org | 347.7 KB | 23 | 否 |
| https://ajax.googleapis.com | 107.4 KB | 3 | 是 |
| https://analytics.python.org | 1.6 KB | 2 | 否 |
| https://2p66nmmycsj3.statuspage.io | 227 B | 1 | 是 |
| https://console.python.org | 17 B | 1 | 否 |
| **小計** | **456.9 KB** | 30 | 23.6% |

### 5. Hacker News

| 來源 | bytes | 請求 | 第三方 |
|---|--:|--:|:-:|
| https://news.ycombinator.com | 9.7 KB | 6 | 否 |
| **小計** | **9.7 KB** | 6 | 0.0% |

### 6. Swift Programming Language

| 來源 | bytes | 請求 | 第三方 |
|---|--:|--:|:-:|
| https://www.swift.org | 1.3 MB | 28 | 否 |
| https://developer.apple.com | 82.8 KB | 1 | 是 |
| https://securemetrics.apple.com | 43 B | 1 | 是 |
| **小計** | **1.4 MB** | 30 | 5.8% |

## 最慢的 5 條資源

| 耗時 | TTFB | 類型 | bytes | 狀態 | 網址 |
|--:|--:|---|--:|--:|---|
| 1478ms | 1477ms | image | 669 B | 200 | https://www.swift.org/assets/images/icon-feed.svg |
| 1465ms | 1464ms | image | 2.2 KB | 200 | https://www.swift.org/assets/images/icon-mastodon.svg |
| 1410ms | 1408ms | image | 356.3 KB | 200 | https://www.swift.org/assets/images/landing-page/swoops/swoop-0.png |
| 991ms | 989ms | image | 782 B | 200 | https://www.swift.org/assets/images/icon-bluesky.svg |
| 991ms | 988ms | image | 432 B | 200 | https://www.swift.org/assets/images/icon-x.svg |

> `耗時` 對主文件而言是「整份文件讀完」，`TTFB` 才是「伺服器幾時回應」。兩個數字量的是不同的東西。

## 記帳健康度

| 指標 | 值 | 不是 0 代表什麼 |
|---|--:|---|
| 環丟棄事件 | 0 | 排行榜只是「最後幾條」 |
| 序號跳號 | 0 | 排空時漏掉事件 |
| 網址被截斷 | 0 | 「最慢那條」看不完整 |
| 取消的請求 | 0 | 使用者或頁面中止（正常） |
| 未知 bytes 的請求 | 0 | bytes 是下限，不是總量 |
