# SPEC — macOS 原生瀏覽器（工作代號：Scope）

> 狀態：Draft v0.1
> 日期：2026-10-24
> 範圍：macOS 桌面（Apple Silicon 優先）
> 一句話：一隻用 Chromium 做內容層、AppKit 做殼、把「知道邊個網站食你幾多資源」當成核心功能的瀏覽器。

---

## 1. 問題陳述

現有選擇都不合用：

- **Safari** 同 macOS 融合最好，但內容層係封閉的。當某個網站食 2GB，你只可以開 Activity Monitor 睇到「Safari Web Content」這個模糊的 process，之後就無路可走。
- **Chrome** 可觀測性好少少（自己嘅 Task Manager），但 UI 層係 Views，Mac 融合差；而且你冇符號表，入唔到內部。
- **Electron / Tauri** 一类做不出 Chrome 一致的渲染（Tauri 用系統 WebView），或者用 HTML 畫 UI 換來 150MB 同非原生手感。

**我們要解決的具體痛點**：當瀏覽器變慢或食資源，使用者（首先是我自己）能在**三次點擊內**知道「邊個 tab、邊個 origin、邊類資源、食咗幾多」，並且在需要時**一路落到 Chromium 的 source line**。

所以本產品的差異化不是「輕」，是**可觀測**（observability）。這點要寫進所有設計取捨裡：任何令「事後查得到」變難的優化，都要先問過。

---

## 2. 目標與非目標

### 2.1 目標（必須達成，按優先次序）

| # | 目標 | 驗收方式 |
|---|---|---|
| G1 | 渲染結果同 Chrome 一致（同一份 Blink / V8 / cc） | 同一個 CEF milestone 對應的 Chrome，對 10 個複雜網站做 pixel diff，無結構性差異 |
| G2 | 殼層達到「Safari 級」macOS 融合（見 §7） | T1 清單全部實作；Handoff／Shortcuts／Services 可用 |
| G3 | 資源歸因：任何 tab 的 CPU／記憶體／網路可歸因到 origin 同資源類型 | §6 面板在 3 次點擊內給出答案 |
| G4 | 可落到 Chromium source line（需自 build 符號） | 在 profile 中由一個 300ms 的 layout 追到 `third_party/blink/` 具體行號 |
| G5 | tab 休眠：背景 tab 不佔 renderer | 10 個 hibernated tab 的額外記憶體 < 30MB |

### 2.2 非目標（明確不做，寫出來防止自己走歪）

- **不做輕量 binary**。預期發佈體積 200–350MB，起步記憶體 180MB+。已接受。
- **不做 extension 系統**（v1）。這是複雜度最大來源，且與 G3 無關。
- **不做跨平台**。Windows／Linux 唔喺視野內，任何為跨平台犧牲 AppKit 深度的設計都否決。
- **不改 Blink 源碼**。見 §5.4。
- **不做 WebKit fallback**。兩套引擎 = 兩套 bug = 兩套 render 不一致。
- **不做帳號／同步**（v1）。本機 profile 為準。
- **不做自家廣告攔截生態**。只做基本 blocklist（§8.6），唔做 filter 語法全支援。

---

## 3. 技術棧（已定案）

| 層 | 選擇 | 理由摘要 |
|---|---|---|
| 殼 | Swift + AppKit（非 SwiftUI 主導） | ObjC interop 免費；responder chain／menu validation／Services／App Intents 原生 |
| 面板 UI | SwiftUI（僅葉節點） | 設定、診斷、command palette 用 SwiftUI 快速迭代 |
| 內容層 | CEF（libcef，windowed 模式） | Chrome 一致的 Blink；為單人 embedder 設計；**不用 OSR** |
| CEF 邊界 | 一條 ObjC++ `.mm` 轉接層 | 一對一型別翻譯，零業務邏輯 |
| 建置 | SwiftPM + shell script 組 `.app` | 終端機優先；CI 友善；唔用 Xcode project |
| 符號／profiling | 自 build Chromium（component）+ Perfetto + Instruments | 見 §9 |

### 3.1 已否決的方案（附理由，防止日後重提）

| 方案 | 否決理由 |
|---|---|
| Electron | UI 用 HTML 畫，Mac 融合即刻出局；記憶體 double；G1 也只係「同 Chromium 一致」而非「同 Chrome 一致」 |
| Tauri | macOS 用 WKWebView，直接違反 G1 |
| Fork `//chrome` | Chrome UI 層係 **Views** 唔係 AppKit，fork 之後 G2 由最強跌到最弱，同時孭起整個 Chrome 維護 |
| 直接嵌 `//content` | API 無穩定性承諾，係團隊級工作量；CEF 係為單人 embedder 設計 |
| Rust（cef-rs / wry） | 危險記憶體工作 99% 已在 Chromium 內（C++）；殼係 Swift 已安全。加 Rust = 多一個 build system + 一條 FFI 邊界，零安全收益 |
| OSR（離屏渲染） | 要自己接系統 IME；中文 IME 下是災難級（候選字窗定位、inline composition、commit 時機）。詳見 §5.3 |
| Servo / Ladybird | 違反 G1；Servo 仍非 daily driver，Ladybird 未到 alpha |

---

## 4. 系統架構

### 4.1 進程模型

```
Scope.app（主進程 = CEF browser process）
├─ AppKit UI（主線程）
├─ libcef（Chromium browser process 邏輯）
├─ Diagnostics sampler（1Hz，背景隊列）
│
└─ Chromium 子進程（由 CEF 管理，非我們啟動）
   ├─ GPU process
   ├─ Network service
   ├─ Storage / Utility
   └─ Renderer × N（每個 site instance 一個，不是每個 tab 一個）
```

**關鍵約束**：主進程就係 Chromium 的 browser process。所以：

- 主進程 crash = app 死。renderer crash 我們可以接住（`CefLoadHandler::OnRenderProcessTerminated`）。
- 任何在主線程做的重活都會拖慢整個 browser process。診斷取樣**必須**在背景隊列，且唔可以喺主線程做字串處理。
- Renderer ≠ tab。一個 tab 可以有多个 renderer（OOPIF），一個 renderer 可以服務多个同 site 的 tab。**所有歸因按 frame/origin 做，唔可以按 PID 做**（見 §6.3）。

### 4.2 消息循環

用 `CefSettings.external_message_pump = true`，由一個高優先級 timer 驅動 `CefDoMessageLoopWork()`，令 AppKit 的 run loop 保持主導權。

> ⚠️ 需在 pin 的 CEF 版本上驗證：macOS 下外部消息泵的建議驅動頻率（過高浪費 CPU，過低令輸入延遲）。驗收標準：閒置 CPU < 0.5%，輸入延遲 < 16ms。

**已知陷阱**（寫下來，因為一定會撞）：

1. CEF 要求 `NSApplication` 子類 conform `CefAppProtocol`，並在 `sendEvent:` 包 `CefScopedSendingEvent`。Swift 做唔到（唔可以 conformance 到 C++ 側 protocol），所以要喺 `.mm` 出一個 `NSApplication` 子類，`main.swift` 用 `NSApplicationMain` 前手動建立它。
2. CEF 內部消息泵在 native modal loop（例如 `NSOpenPanel`）期間會卡住。開 panel 前後要明確處理。
3. `NSApplication.terminate` 要改成先 `CefShutdown()` 再退出，否則會有半死狀態。

### 4.3 模組地圖

```
browser/
├─ Package.swift
├─ Sources/
│  ├─ Shell/              # AppKit：ScopeApplication、Window、TabStrip、Split、Menu
│  ├─ Browser/            # Tab 模型、TabManager、Session、Profile
│  ├─ Content/            # 對 Bridge 的 Swift 側協定（ContentSurface）
│  ├─ Bridge/             # ★ 唯一 .mm：CEF 轉接
│  ├─ Diagnostics/        # 取樣、歸因、trace 控制、報告匯出
│  ├─ Palette/            # ⌘K command palette（SwiftUI）
│  └─ Settings/           # 偏好設定（SwiftUI）
├─ Resources/
│  ├─ Info.plist
│  ├─ Scope.entitlements
│  └─ blocklist.txt
├─ cef/                   # CEF distribution（gitignore；由 build-cef.sh 產出）
├─ scripts/
│  ├─ build-app.sh        # 組 .app + copy framework + codesign --deep
│  └─ build-cef.sh        # automate-git.py 包裝（第一日寫好，唔跑）
└─ docs/
   ├─ SPEC.md             # 本文件
   └─ decisions/          # ADR，每次架構級決定一篇
```

**邊界規則（硬性）**：

- `Bridge` 以外，任何目錄都唔可以 `import` CEF 相關 header。
- `Bridge` 內只做型別翻譯 + 生命週期轉發。**唔可以有 `if` 判斷業務邏輯**。所有決策在 Swift 側。
- `Diagnostics` 唔可以依賴 `Shell`（要可以獨立測試）。

---

## 5. 內容層規格

### 5.1 版本策略

- Pin 一對 **CEF stable branch + 對應 Chromium milestone**（寫此 spec 時係 151 系）。配對關係以 `CHROMIUM_BUILD_COMPATIBILITY.txt` 為準，**不可自行配**。
- 升級節奏：每 2 個 milestone 一次（約每 8 週），固定走一次回歸清單。
- 永不追 trunk。追 trunk = 每週 rebase = 冇時間做產品。

### 5.2 每個 tab 一個 `CefBrowser`

- 用 windowed 模式：`CefWindowInfo` 指定 parent 為 tab 的 `NSView`。
- 每個 tab 一個獨立 `CefRequestContext` 會太重（cache／cookie 分離）。**預設共用 default context**，只有「分離 profile / 私密瀏覽」才開新 context。
- Tab 生命週期：`create → load → background → hibernate → restore → destroy`。休眠細節見 §5.5。

### 5.3 為什麼必須 windowed（決策記錄）

OSR 會令 web content 完全由我們合成。代價：

- 系統輸入法必須自己接：`NSTextInputClient` 全套，包含 marked text、候選字窗定位、`firstRectForCharacterRange`。**中文／日文輸入在 OSR 下最常見的 bug 是候選字窗飄到螢幕角落**，因為 Chromium 唔知 caret 在螢幕哪裡。
- 失去 Chromium 自己的 hit testing、drag image、context menu 定位、原生捲動慣性。
- 多一層 IOSurface → 紋理拷貝，影片播放功耗上升。

換來的好處（可自訂合成、可以做 fancy 轉場）對本專案**零價值**。所以：windowed，寫死。

### 5.4 不改 Blink（決策記錄）

想改之前，先按此順序找替代：

1. CEF handler（`CefRequestHandler`／`CefDisplayHandler`／`CefKeyboardHandler`…）做得到嗎？
2. User script / user stylesheet（`CefRenderProcessHandler::OnContextCreated`）做得到嗎？
3. Prefs / command line switch 做得到嗎？

三樣都唔得，才考慮 patch。**注意**：G3／G4 完全唔需要改 Blink，只需要 (a) handler 回調、(b) 符號表。呢個區別是本專案能成立的基礎。

### 5.5 Tab 休眠

- 觸發：背景 tab 超過 `N` 分鐘（預設 15），而且七個守衛全部**明確安全**：

  | 守衛 | 條件 |
  |---|---|
  | `playingMedia` | 有 `<video>`／`<audio>` 在播（未靜音、未暫停、`readyState > 2`） |
  | `unsubmittedForm` | 有使用者打過字而未提交的欄位。判斷用載入完成時裝上的 capture 階段 `input` 監聽，**不是**比 `defaultValue` —— 後者會把 React 預填的搜尋框（Google、YouTube）永遠當成「有未提交內容」 |
  | `activeDownload` | 這個 tab 有未結束的下載 |
  | `findBar` | find bar 開著而且有 query |
  | `loading` | 仍在載入（含「叫了 `load()` 但第一個載入事件未到」—— 新 tab 的 renderer 起動要幾百毫秒，那段時間 `isLoading` 仍然是 false） |
  | `postResultPage` | 當前 history entry 是 POST 的結果（`HasPostData()`） |
  | `jsDialog` | 有 `alert`／`confirm` 開著（`CloseBrowser` 會卡住） |

  - 守衛是**三態**（安全／不安全／未知），不是 `Bool`。未知與不安全在決策上等價（都不休眠），但理由分開記：「未知」是我們自己的問題（JS 逾時、狀態未收到），值得修；「不安全」是使用者的狀態，不該修。忘了問的守衛一律當未知 —— 白名單方向。
  - 一次只休眠一個（D3），掃描 30 秒一次；同時在飛的上限是 1，回歸有斷言鎖住。
  - `firstBlocker` 回報理由時分兩輪：先找「明確不安全」，再找「未知」。原因是有些守衛答不出來是**因為**另一個守衛的狀態（`alert()` 會阻塞 renderer，於是 media／form 兩條都逾時），一輪掃完會把 log 寫成「未知：playingMedia」，令人去看錯的地方。

- 動作：**在離開前台那一刻**截 snapshot（`CGWindowListCreateImage` 截的是視窗；在休眠那一刻才截，會截到前台那一頁）→ 寫 PNG（上限 2400px 寬、3MB，超過降 @1x；最多留 40 張、7 天）→ `CefBrowserHost::CloseBrowser(force)` → 記錄 `{url, title, scrollY, snapshotName}`。
  - 休眠中的 tab **只持有檔名，不持有解碼後的 bitmap**（D10）。一張 1180×760 @2x 解碼是 14MB，九張就是 126MB，而它們 99% 的時間沒有人看。
  - 拿不到畫面時**照樣休眠**，用文字卡片（D2）。截不到圖不是「佔住一個 renderer」的理由。
  - 記錄裡沒有 `historyIndex`、沒有 `formState`：前者 CEF 重建不了（見下），後者我們選擇不做（一個「幫你填回表單」的功能，錯一次比不填更糟）。

- 還原：同一輪 runloop 先掛上 snapshot 那一層（避免白閃）→ 下一輪建引擎 → 載入 → 捲回上次的位置 → 收起那一層。
  - 實測（本地快取頁，10 次）：可互動中位數 **43ms／最大 221ms**（M3 C4，暖機狀態）、
    再測 **39ms／最大 74ms**（M3 C8，同一個台、同十次循環）；snapshot 第一幀在
    同一輪 runloop 內可見。
  - 捲動位置在「離開前台」與「休眠」兩個時機各讀一次；還原之後由**我們自己讀回** `window.scrollY` 記帳，不靠頁面的 scroll 事件（監聽器在載入後 50ms 才裝上，讀回的第一次 `scrollTo` 不會被它看到）。
  - **history 不會重建**（CEF 沒有 API）：還原之後 `canGoBack == false`。這是結構性事實，已用斷言鎖住，不當 bug 修。

- 驗收（G5）：10 個 hibernated tab 額外記憶體 < 30MB；還原到可互動 < 300ms（本地快取）。實測見 §8.6 第六次。

- 已知限制（誠實列，不是待辦清單）：
  - 跨來源 iframe 裡的播放器（YouTube 嵌入、Vimeo）對 `playingMedia` **不可見** —— 它問的是主 frame 的 DOM。
  - WebAudio 播放不算 media（沒有 `<audio>` 元素）。
  - `contenteditable` 只在有焦點時才算「未提交內容」。
  - 只讀主 frame 的 `window.scrollY`：Gmail／Twitter 那種「內部容器自己捲」的頁面，位置會回到 0。
  - 捲動的最後 300ms 之內按 ⌘Q，那段位置會失（頁面回報是 300ms 節流的）。
  - `scroll_y` 的 0 分不出「在頂部」與「不知道」；`HibernatedState.scrollY` 的 `nil` 才代表不知道。

### 5.6 內容攔截（blocklist）

Chromium embedder **冇** `WKContentRuleList` 等價物。做法：

- 在 `CefRequestHandler::OnBeforeResourceLoad` 攔截。
- 規則引擎：域名 hash set（bloom filter 前置），**唔可以用 regex per-request**。目標 < 5µs／請求。
- v1 只支援：域名封鎖、第三方請求封鎖（first-party 例外清單）。唔做 element hiding（要 CSS 注入，破壞 render 一致性風險）。
- 驗收：載入一個重廣告網站，請求數下降 > 40%，頁面載入時間唔變差。

---

## 6. 可觀測性子系統（G3，本產品的核心）

### 6.1 三個資料來源

| 來源 | 取得方式 | 頻率 | 成本 |
|---|---|---|---|
| 進程資源 | `proc_pid_rusage`（每個 renderer／GPU／network 子進程） | 1Hz | 極低 |
| 網路 | `CefRequestHandler::OnResourceLoadComplete` → url、resource type、bytes、timing、frame origin | 每請求 | 低 |
| 頁面執行 | `CefRenderProcessHandler::OnContextCreated` 注入 `PerformanceObserver` | 事件驅動 | 中（JS 開銷） |
| Trace | CEF trace API（Perfetto categories：`blink`、`cc`、`viz`、`v8`、`toplevel`） | 手動觸發 | 高（只在調查時開） |

**注入的 JS 必須可完全關閉**（設定項）。它會影響 render 效能，違反 G1 的「一致」精神，所以要明確標示「觀測模式」狀態。

### 6.2 升級階梯（寫進 UI，唔止寫進文件）

這是產品行為，不是工程筆記：

1. **L1 面板**（免費）：每個 tab 的 CPU 曲線、RSS、網路 bytes by type、top 5 慢資源。永遠開啟，1Hz 取樣。

   > 實作狀態（2026-11-04，M2 C3）：即時數值、長條、來源三層鑽取、`—` 三態已完成。
   > **CPU 曲線未做** —— 它要每個 tab 養 60 個樣本的環，而「邊個正在燒 CPU」
   > 用即時數字已經答得到；曲線回答的是「趨勢」，跟 24 小時聚合一起排到 M2.5。
   > 這一行留在這裡，是因為不想讓 SPEC 寫著一個不存在的功能。
2. **L2 錄 trace**（幾分鐘）：一鍵錄 5 秒 Perfetto trace，匯出 JSON，開 Perfetto UI。
3. **L3 符號 build**（幾小時，一次性）：當 L2 的 trace 只見到 `0x7ff...` 或見到 `cc::LayerTreeHost::...` 但你想知**為什麼**時，切到 `Debug-component` build + lldb。

**UI 必須在 L2 的結果頁提示 L3 的存在**（"想睇到這條 frame 的 C++ 行號，需要符號 build"）。否則你會忘記自己有這個能力。

### 6.3 歸因模型（最難的部分）

問題：一個 300ms 的 layout 屬於邊個 tab、邊個 origin。

- **唔可以用 PID 對 tab**。site isolation 下一個 tab 可以有多个 renderer（OOPIF），一個 renderer 服務多个同 site tab。
- 正確的鍵：`(browsing_instance_id, site_instance, frame_routing_id)` → 由 CEF 的 frame 標識取得 → 對應到 `TabModel`。
- 若 pin 的 CEF 版本冇直接暴露 OS process id：改用「子進程列表 + 啟動 handshake」對應（`OnRenderProcessThreadCreated` 時記錄），並在 `Diagnostics` 中容許「unknown process」的降級顯示。

> ✅ **2026-11-02 已驗證（M2 第一個 spike，結論推翻上面兩條）**：CEF 156 的 `include/` **完全沒有** OS pid API —— `grep -rniw "pid"` 在排除 `capi/` 之後只剩一條 log 設定檔的註解；`CefBrowser`／`CefBrowserHost`／`CefFrame` 都沒有 `GetOSProcessId` 之類。`CefFrame::GetIdentifier()` 存在但回的是「globally unique identifier」字串，不含 pid。另外 `browsing_instance_id`／`site_instance`／`frame_routing_id` 這三個詞在 CEF 的公開 API 裡**不存在**（那是 Chromium 內部的型別，embedder 拿不到）。
>
> 因此歸因改為：**renderer 主動送 `(getpid(), browser->GetIdentifier())` 回 browser**（實測以 `OnContextCreated` 為主力 —— `OnBrowserCreated` 在 5 個 tab 中只觸發 3 次，且 `SendProcessMessage` 會對 detached frame 靜靜丟棄）。用 `browser_id` 做主鍵，OOPIF 天然聚成「同一 tab 的多個進程」，正是我們要的 tab 總量。代價是四個 helper 共用的那支 binary 要編一個 `CefApp`。詳見 `docs/plans/M2.md` §1、D1、§7。

### 6.4 資料模型

```swift
struct TabSample {
    let tabID: UUID
    let timestamp: Date
    let cpu: Double          // 百分比，跨所有關聯子進程
    let residentBytes: UInt64
    let diskReadBytes: UInt64
    let wakeups: UInt64
}

struct ResourceSample {
    let tabID: UUID
    let origin: String
    let url: URL             // 進聚合層之前已去掉 query／fragment（M2 D7）
    let type: ResourceType   // document/script/css/image/font/xhr/media/other
    let transferBytes: Int   // < 0 → 未知，不是 0（快取命中才是 0）
    let durationMS: Double   // 由開始載入到「整份內容讀完」
    let ttfbMS: Double?      // 由開始載入到「收到回應標頭」；nil = 未知
    let isThirdParty: Bool
}

// durationMS 與 ttfbMS 不可以合併成一個數字。實測（2026-11-03）同一個
// wikipedia 主文件：TTFB 230ms、duration 9664ms。前者是伺服器幾時回應，
// 後者幾乎等於整頁載入時間；只有一個數字時，兩種完全不同的原因
// （伺服器慢 / 頁面大）會長得一模一樣。

struct LongTaskSample {
    let tabID: UUID
    let frameOrigin: String
    let startMS: Double
    let durationMS: Double
    let attributionScript: String?
}
```

保留策略：1Hz 取樣 ring buffer 保留 10 分鐘（記憶體上限約 10MB）；聚合到 1 分鐘粒度保留 24 小時；再長只存每日總量。

### 6.5 隱私邊界（硬性）

- 所有診斷資料**只在本機**。冇任何遙測上報，包括匿名。
- 匯出的 trace／報告預設**移除 URL query string 同 cookie**，只保留 origin + path。
- 私密瀏覽窗口唔取樣、唔記錄、唔可以匯出。

**匯出檔的契約（M2 C4 實作，`scope.observability/1`）**

| 規則 | 為甚麼 |
|---|---|
| 消毒在**事件進入聚合層**那一刻做，不是匯出時才做 | 中間任何環節（log、crash report、將來的除錯輸出）都可能把記憶體裡的東西印出去 |
| `file://` 只留檔名（`file://<檔名>`），來源一律歸成 `file:` | 本機路徑會泄漏用戶名與目錄結構。2026-11-04 實測撞到：我們自己的 `newtab.html` 完整路徑進了「最慢資源」 |
| 量不到寫 `null`（JSON）／`—`（Markdown），**永遠不是 0** | 「不知道」與「沒有在用」是相反結論 |
| 匯出前後各掃一次（記憶體字串 + 磁碟上的 bytes） | 逐欄位檢查只覆蓋「我記得要消毒的地方」 |
| JSON 用 `sortedKeys` | 鍵次序固定，兩份報告才可以 `diff` |

> ⚠️ 這一節的規則要寫在**程式**裡才有用：D7 的「`file://` 只留檔名」在計劃裡寫了
> 六個 checkpoint，直到 C4 實測才發現 `sanitize()` 從來沒有實作它。計劃與實作之間
> 的差額，只有「用真資料跑一次並掃描輸出」才照得出來。

---

## 7. macOS 融合清單

### T1（M0–M1 必須有）

- [x] 原生 `NSWindow`（`NSWindowStyleMask.fullSizeContentView`、`titlebarAppearsTransparent`、自訂 titlebar 高度）
      —— `BrowserWindowController.swift:98–106`；標題列高度由 `TabStripView.Metrics.height = 36` 決定
- [x] 自訂 tab strip（`NSView` + 手寫 drag & drop；**不用 SwiftUI**）
      —— `TabStripView: NSView`，拖放三段自己實作（見 §8.2）；SwiftUI 只用在命令面板與下載面板
- [x] ⌘L omnibox（自繪 suggestion list）、⌘T／⌘W／⌘⇧T／⌘1–9
      —— `MainMenu.swift:82–88`（⌘L／⌘T／⌘W／⌘⇧T）與 `:166–176`（⌘1–⌘8 選第 n 個、⌘9 最後一個）
- [x] ⌘K command palette（SwiftUI）—— `CommandPalette.swift`（`NSHostingView` + 無邊框視窗）
- [x] 標準 Edit／View／History／Window 選單 + 正確 `validateMenuItem`（呢個係「像 Mac app」的最大來源）
      —— `BrowserWindowController.swift:912`；狀態由 `BrowserCommands` 每次分頁變更重算，不在驗證時碰 `TabStore`
- [x] 右鍵選單（CEF context menu → `NSMenu`）—— `ScopeBrowserView.mm` 的 `CefContextMenuHandler`
      （`OnBeforeContextMenu` → `ContextMenuBuilder` 純函式 → `NSMenu`；**觀感**要用家判斷，見 M1.5 §8 C1）
- [x] Services 選單（支援「用 Scope 開啟選中的 URL」）—— M1.5 C7：`NSServices` 宣告 + `NSApp.servicesMenu`；訊息落在 `AppDelegate`（responder chain 查得到，這一條是診斷的一部分）。**沒有**用 `NSPerformService`：那是「我們去叫別的 app 做事」，方向相反（見 §8.9）
- [x] 分享 —— M1.5 C7：**不是** `NSSharingServicePicker`。實測它在這部機畫不出任何視窗（連最小 AppKit 程式也一樣），所以自建 `NSMenu`：拷貝連結（我們實作）＋ 系統服務清單（`sharingServices`，依帳號／安裝的 app 而變）。理由與代價見 §8.9
- [x] 拖放：URL 拖入、tab 拖出成新 window、圖片／檔案拖入 web view —— M1.5 C6：`URL`／檔案／像網址的文字拖到分頁列 → 開分頁（`javascript:` 與普通文字拒絕，並記下原因）；檔案拖到 `<input type=file>` 與 URL 拖到頁面**由 Chromium 自己的放置目標處理**（用合成 `NSDraggingInfo` 驗到：檔案進到 input、URL 在同一分頁導航）；tab 拖出 → 新視窗同 URL、原 tab 關閉（**選項 A：不保留 back/forward 與頁面狀態**，見 §8.2）。跨視窗搬 tab 做不到（browser 綁定建立時的 `CefWindowInfo`）
- [x] 原生 find bar（⌘F）—— Chromium 有自己一套，UI 用我們的，行為委派給它（M1.5 C2：`n/m` 逐 tab、ESC 清高亮；見 M1.5 §8 C2）
- [x] 下載：`CefDownloadHandler` + 原生進度 UI（決策見 §8.4；M1.5 C3：同名 ` (1)`、取消後無殘骸、下載期間主執行緒最大停頓 57–65ms）
- [x] 系統預設瀏覽器註冊（`CFBundleURLTypes` + `LSHandlerRank`）—— M1.5 C5：系統把 Scope 列為 http／https 的處理程式；**冇自動改使用者的預設瀏覽器**（見 §8.7）
- [x] 狀態恢復（自管 session，M1.5 C4：SQLite `session.db`、只載入 active tab、其餘 hibernated；見 §8.2）

### T2（M3 之後）

- [ ] Handoff（`NSUserActivity`，`NSUserActivityTypeBrowsingWeb`）
- [ ] Shortcuts / App Intents：「開新 tab 並載入 URL」「取得當前頁面標題／URL」「開啟閱讀模式」
- [ ] Keychain autofill（`SecItem` + 系統 autofill 提示）
- [ ] Touch ID 解鎖密碼庫
- [ ] Quick Look（下載檔案）
- [ ] 系統通知（下載完成、權限請求）
- [ ] 分屏（`NSSplitViewController` + 兩個 content surface）
- [ ] 垂直 tab（純 UI，可選）

### T3（永遠做不到，寫出來避免浪費時間）

- Apple Pay / Wallet on the web（需 Apple 批准 + 商戶配置，只 Safari）
- iCloud Private Relay
- iCloud Tabs / 閱讀列表同步（私有 API）
- Safari Reader 引擎本體（可自己實作等價物，但不是同一個）
- 系統節能模式下的 OS 級調度特權

---

## 8. 其他子系統規格

### 8.1 Profile 與儲存

- 單一 default profile（`~/Library/Application Support/Scope/Default/`）。
- 儲存：SQLite（tabs session、history、downloads、diagnostics 聚合）。第一組表是 session（schema v1，見 §8.2）；同一支 `SessionStore` 之後會加 history 與 downloads，所以 schema 有版本號與遷移位置。
- Cookie／cache 由 CEF 自己的 `cache_path` 管理，**唔要**自己再存一份。

### 8.2 會話恢復

- 寫入：**合併式節流** 5 秒（第一次變更排一個五秒後的寫入，之後的變更只更新內容），另加 ⌘Q 的同步寫入。
  - 原本寫「每次變更 debounce」，M1.5 C4 改。理由：純 debounce 在連續操作（切分頁、打字半小時）之下永遠不會寫，crash 之後失去的是**整段**會話；合併式節流最壞每五秒寫一次，任何時候 crash 最多失去五秒。
  - **捲動也算「變更」**（M3 C7 加）。原本只有分頁層面的變更（開關、切換、標題）才會排寫入，於是「在同一個分頁捲了半小時然後 crash」會失掉整段位置 —— 與回到頂部同一個感覺。捲動回報本身是 300ms 節流的，所以最多每 5 秒一次寫入。
- 恢復策略：crash 與正常退出都恢復全部分頁。`clean_exit` 有記錄，但**未**用來改變行為 —— 它是日後「上次沒有正常結束，要恢復嗎？」提示的依據；存了而不用的欄位要在這裡說清楚，否則下一個人會以為它已經有效。
- **只載入 active tab，其餘 hibernated**（`HibernatedSurface`，不建立 renderer）。實測：5 個分頁恢復之後只有 2 個 renderer（1 個真的 + 1 個 CEF 的 spare），切到一個休眠分頁之後變 3 個。
- 資料庫：`~/Library/Application Support/Scope/Default/session.db`。**schema v2**（M3 C6）：`schema_version`（版本）、`session_tabs`（position / url / title / is_active / **scroll_y**）、`session_meta`（clean_exit / saved_at）。
  - `scroll_y REAL NOT NULL DEFAULT 0`：0 是合法值（在頂部），所以「舊資料列」與「在頂部」在資料庫裡分不出 —— 這是刻意的取捨，`HibernatedState.scrollY` 的 `nil` 才代表「不知道」。壞值（負數、NaN、`inf`）一律歸 **0** 而不是夾到範圍內：一個夾出來的值會令使用者回到一個他從來沒有到過的位置。
  - **遷移**：先讀版本、再 `PRAGMA table_info(session_tabs)` 判斷欄位是否存在，缺才 `ALTER TABLE ADD COLUMN`（`CREATE TABLE IF NOT EXISTS` 不會加欄位）。版本號比程式新（例如 99）→ **拒絕開啟並保留檔案原狀**，不是「盡量讀」。
  - 遷移前 `cp` 一份 `<path>.v1.bak`（連 `-wal`／`-shm`），**在開檔之前**複製（開了之後 WAL 可能已經被改寫），而且**不覆寫**已存在的備份。備份檔目前沒有 UI 提示 —— 使用者不會知道它存在。
  - 實測：真實的 5 分頁 v1 資料庫 → 遷移之後網址與次序不變、`scroll_y` 全 0；再開一次不會重複遷移。
- 寫入是**單一交易**（`BEGIN IMMEDIATE` → DELETE → INSERT → COMMIT）；失敗回滾，寧願保留舊會話，也不會留下一份刪了一半的清單。
- **不存 window frame**：SPEC 原本列了 `window_frame` 欄位，C4 取消。`setFrameAutosaveName` 已經是這件事的正確答案（它處理多螢幕、換解像度、離開螢幕之後的回收），再加一個來源只會令兩者打架。
- 診斷檯與量測腳本一律 `SCOPE_SESSION_OFF=1`：不讀也不寫使用者的會話。否則每一節診斷都會「恢復」上一節留下的分頁。

### 8.3 權限

- 地理定位、通知、鏡頭／麥克風、剪貼簿：由 `CefPermissionHandler`（或 `CefRequestHandler` 對應回調）攔截 → 我們的 UI → 記入 per-origin 設定。
- 預設全部 deny（`ask` 模式會令人麻木，直接 deny + 記住例外）。

### 8.4 下載

- 用 CEF 的 download handler 取得進度；**目的地由殼層決定**（`OnBeforeDownload` 回一個完整路徑），檔案寫入仍然經 Chromium 的 download pipeline。
- **原決定是「檔案寫入交回 Swift 側」，M1.5 C3 改了。** 理由：用 `NSURLSession` 重抓一次會失去 CEF 的 cookie／session／POST body，令「登入後才下載」的連結變成 401；自己用 `CefURLRequest` 寫則等於重做 redirect、range、`Content-Disposition`、暫存檔命名 —— 每一項都有自己的 bug，而我們要的是「下載能用」。改為「路徑由我們決定、寫入交給引擎」，代價是殘骸要自己清（取消／失敗時刪 `<目的地>` 與 `<目的地>.crdownload`）。
- 目標目錄預設 `~/Downloads`（`SCOPE_DOWNLOADS_DIR` 可覆寫，診斷用 —— 否則 macOS 的資料夾權限提示會令自動化卡住），同名衝突用 `(1)` 後綴，同 Safari 一致。

### 8.5 錯誤頁

- 自己畫（`NSView` + 說明 + 重試），唔要用 Chromium 內建 error page。原因：錯誤頁是「融合感」最容易加分的表面，也是我們顯示「這個網站的連線失敗是因為 X」的地方（可對接 `net::ERR_*` code 做中文解釋）。

### 8.6 效能預算（非功能需求）

| 指標 | 目標 | 量測方法 |
|---|---|---|
| 冷啟動 → 殼可互動 | ~~< 250ms~~ **< 900ms（冷）／< 300ms（暖）** | signpost |
| 冷啟動 → 首頁可見 | < 1200ms（warm cache） | signpost |
| 閒置 CPU（1 tab，靜態頁） | < 0.5% | `top` 取 60s 平均 |
| 記憶體（1 tab，靜態頁） | < 350MB | 自己量（見下） |
| 每個 hibernated tab | < 2MB | 同上 |
| 輸入到 scroll 反應 | < 16ms | trace `input` → `scroll` |

> 注意：呢啲數字**唔係**「輕量」承諾。350MB 是 Chrome 級的成本。我們賣的是可觀測，不是體積。寫在這裏是為了防止自己用「反正是 Chromium」當藉口放棄優化。
>
> **2026-10-29 修訂（M1 C1）**：啟動預算由 250ms 放寬到 900ms。原因不是「做不到就改目標」，而是實測證明原本的假設（先出窗、後 init 引擎）**不可行**：在 run loop 之內呼叫 `CefInitialize` 會令 app 在 1.4 秒後 SIGTRAP。順序只能是 `CefInitialize` → `CefRunMessageLoop` → 視窗，所以 `dlopen + init` 的 450–600ms 一定在「殼可互動」之前。詳見 `docs/plans/M1.md` §5.2。
>
> **2026-11-01 補充（M1 C3）：第一次有實測數字。** 10 個本機分頁 = **11 個 renderer、全部 helper 合計 520MB**（基準 1 個分頁 143MB），邊際成本約 **42MB／分頁**；關閉後回落到 120MB（含一個 spare renderer），重開一輪不累積。
>
> 量測方法也改了：`ps` 在這個環境不可用（EPERM），改用 `PROC_ALL_PIDS` + `proc_pid_rusage` 的 `ri_phys_footprint`（即 Activity Monitor 顯示的數字）。**不要用 `proc_listchildpids`**：它少報（10 個分頁只回 3 個）。詳見 `docs/plans/M1.md` §5.8。

> **2026-11-01 第二次實測（M1 C5）：量到三個數字，其中一個推翻上一段的隱含假設。**
>
> | 指標 | 實測 | 判定 |
> |---|---|---|
> | 啟動 → 首頁可見（暖 cache，5 次） | 418 / 504 / 557ms（中位數 **504ms**） | 在 900ms 內 |
> | 記憶體（1 tab，`example.com`） | **257MB**（主進程 83 + helper 175） | 在 350MB 內 |
> | 記憶體（10 個真實網站） | 峰值 **2.25GB**，穩定 1.6–1.9GB；24 個 renderer | 見下 |
> | 30 分鐘 soak | 0 次 renderer 崩潰、0 次主執行緒卡頓、0 份新 crash report | PASS |
>
> **上一段說「邊際 42MB／分頁」只在同源頁面成立。** 真實網站是 **2.4 個
> renderer／分頁**（site isolation：跨站 iframe 各自一個進程），10 個網站
> 的 renderer 是 24 個而不是 11 個。M3 的休眠設計**不可以**假設
> 「一個分頁一個 renderer」—— 要休眠一個分頁，等於要處理它的全部 OOPIF。
>
> 另外：記憶體峰值出現在「載入完成」那一刻而不是最後，所以判斷泄漏要用
> 「穩定基線 vs 結束」而不是「起始 vs 結束」。主進程在 30 分鐘內由 127MB
> 升到 189MB，但後半段斜率只有 +0.7MB/分鐘且已出現平台 —— 是快取，不是
> 泄漏。詳見 `docs/plans/M1.md` §5.9。

> **2026-11-05 第三次實測（M2 C5）：觀測層自己的成本，以及一個「量不出來」的教訓。**
>
> | 指標 | 實測 | 判定 |
> |---|---|---|
> | 觀測層自報工時（1 個空白頁） | 1.8ms／秒 ≈ **0.18%** 一個核心 | 遠低於 1% |
> | 觀測層自報工時（10 個真站） | 3.5ms／秒 ≈ **0.35%** | 遠低於 1% |
> | 整機 CPU 差（閒置、內容固定、1Hz） | **+0.37 ～ +1.21pp**（兩次） | 壓在 1% 線上 |
> | 同上但 0.5Hz | **+0.37pp** | 通過 |
> | 30 分鐘 soak（10 真站） | 0 崩潰、0 卡頓、0 新 crash、記憶體 +19.4%、PASS | PASS |
>
> **為甚麼「自報 0.18%」與「整機差 1pp」可以同時成立**：差額幾乎全部是
> *喚醒* 而不是 *工作* —— 每秒叫醒主執行緒一次，CEF 的訊息泵、合成器、
> run loop 都跟著走一輪（每次約 6–8ms）。把頻率降到 0.5Hz，差額由 0.93pp
> 降到 0.37pp，而自報工時只由 0.18pp 降到 0.09pp。兩個獨立證據指向同一個結論。
>
> **因此「觀測層的成本」不可以這樣量**：拿兩次 10 真站的 soak 相減。實測那條路
> 給出 +8.2pp，而同條件校準的噪音下限只有 1.3pp —— 差額裡裝的是頁面內容
> （兩臂的 renderer 數目 19 vs 18，多一個 OOPIF 就是多一個進程）。
> 量觀測層要用**內容固定**的閒置探針（`MODE=idle ./scripts/soak-ab.sh`）。
> 詳見 `docs/plans/M2.md` §12。

> **2026-11-09 第四次實測（M1.5 C8）：啟動沒有變慢，變慢的是我的量法。**
>
> | 指標 | 實測 | 判定 |
> |---|---|---|
> | 啟動 → 首頁可見（預熱後 5 次，三次獨立量測） | 中位數 **571／626／553ms** | 900ms 內 |
> | 啟動分段（穩態） | `dlopen` **35–55ms**、`CefExecuteProcess` **0–5ms**、`CefInitialize` **84–105ms** | 與 M1 同級 |
> | 30 分鐘 soak（10 個真實網站） | 0 renderer 崩潰、0 主執行緒卡頓、0 新 crash；記憶體 +22.0%（300s 基線 1.46GB → 結束 1.78GB） | PASS（門檻 35%） |
> | 觀測層成本（soak 期間） | 1.65＋1.00＋0.39 ms／秒 ≈ **0.30%** 一個核心 | 遠低於 1% |
>
> **C1–C7 之後第一次量到「引擎 683ms、最慢 3034ms」，看起來像回歸，其實是量測緊接
> 在 `build-app.sh` 之後** —— 磁碟剛寫完幾百 MB，`dlopen` 341MB 的 framework 全部要
> 從磁盤讀。分段之後看得清清楚楚：那一次的 `dlopen` 累計 2564ms，而 `CefInitialize`
> 仍然是 84–105ms。
>
> 所以量測協定改成「先預熱一次、丟棄」。**判定條件沒有放寬**（最慢一次 ≤ 900ms
> 仍然不變），預熱那次的數字也仍然印出來（實測 887ms／367ms 引擎），
> 因為它正好是「冷 dlopen 有多貴」的唯一證據。
>
> 分段計時（`ScopeEngine.mm` 的 `TraceStep`）是這一輪唯一新增的程式碼，而它是
> 為了回答「我們的東西有沒有拖慢引擎」——`CefClient` 的 `Get*Handler` 是 O(1)，
> 實測也確認了；但「沒有拖慢」這句話在分段之前是**推測**，現在是數字。

> **2026-11-10 第五次實測（M2 的 Chrome 對照）：不是比例膨脹，是每個 renderer 的固定成本。**
>
> | 分頁 | Scope | Chrome | 差 |
> |---|--:|--:|--:|
> | Example Domain | 36.5 | 19.7 | +16.8 |
> | Wikipedia | 75.3 | 58.7 | +16.6 |
> | Python.org | 57.2 | 36.4 | +20.8 |
> | Hacker News | 38.5 | 20.5 | +18.0 |
> | Swift.org | 93.4 | 56.6 | **+36.8** |
>
> 用**同一刻、兩邊都靜置 12 分鐘以上**的穩定值重測：Scope 36.1／79.1／60.6／39.3／77.6
> 對 Chrome 19.8／58.7／39.0／20.5／50.9，**中位數 55.4%、最大 91.7% → 仍然 FAIL**。
> 絕對差 **+16.3～+26.7MB**，比百分比穩定得多。第一次的 65% 含「量到載入後峰值」
> 的偏差（`report.sh` 只等 75 秒 —— 那是協定缺陷，不是產品缺陷）。
>
> 按計劃 §8 的規則結論是 **FAIL**。但差距的形狀是
> **每進程固定 ~16MB**（穩定值：四頁 +16.3～21.6，Swift +26.7），扣掉之後
> 前四頁的內容記憶體只差 1–13%。`vmmap` 顯示那 16MB 集中在 `__DATA_CONST`（Chrome 的 framework
> 在 dyld shared cache、CEF 的不在）與 PartitionAlloc arena（Chrome 有記憶體
> 壓力信號會 trim，CEF 沒有）。H3（Task Manager 的 Memory Footprint ＝
> `phys_footprint`）用 Process ID 逐個對過，差異 ≤ 0.4MB。
>
> 詳見 `docs/reports/2026-11-10-chrome-compare.md`。**這一條未達成，沒有調參數
> 讓它變成 18%。**

> **2026-11-15 更正（M3 §0.1）：休眠**不會**令上面的 55.4% 變好。**
>
> `docs/plans/M2.md` §13 曾經把「對背景 tab 施壓（trim PartitionAlloc arena）」
> 列為 55.4% 的解方之一，並指向「M3 的休眠」。那句話是錯的，M3 開工前就更正了
> （`docs/plans/M3.md` §0.1），這裡補上，因為 §8.6 是數字的地方。
>
> 理由：55.4% 是「5 個 tab 全部活著」時逐個 renderer 的比較。M3 的休眠只處理
> **背景** tab，所以 (1) 那個對照要重做時，4 個背景 tab 已經沒有 renderer 可量；
> (2) 使用者真正在看的第 5 個 tab，記憶體**一個 byte 都不會變**；(3) 所以前景
> 那一個的 55.4% 仍然是 55.4%。要壓低它只有兩條路，都不屬於 M3：降低每個
> renderer 的固定成本（build 層：`__DATA_CONST` 共享、CEF 打包方式），或者把
> 「固定基線」與「內容記憶體」分開報告（度量方法）。

> **2026-11-15 第六次實測（M3 C8）：休眠的帳要與「去過九個站」的帳分開。**
>
> 十個真實網站（與 soak 同一份清單），每個相位靜置 10 分鐘、取樣 5 次取中位數：
>
> | 相位 | 內容 | 總 footprint | renderer |
> |---|---|---:|--:|
> | A | 只有 1 個分頁，**未去過**其餘九個 | 257.7MB | 2 |
> | B | 1 active ＋ 9 hibernated | 334.8MB | 2 |
> | C | 把那九個關掉之後 | 334.2MB | 2 |
>
> - **G5 判定（`B − C`）：+0.6MB，每個休眠分頁 0.07MB → PASS**（門檻 30MB／3MB）。
> - `B − A = +77.1MB`，但這 77MB **不是**休眠的成本：主進程 +35.6MB、
>   `Scope Helper`（網絡服務等，三個）×3 +40.6MB、renderer **+0**。它花在
>   「去過九個真實網站」本身（共享快取、TLS session、主進程簿記），把那九個
>   分頁關掉之後它仍然在。計劃 §4 原本的算式就是 `B − A`；照它判，這一輪會得到
>   一條「休眠只關了畫面」的 FAIL，而真相是九個休眠分頁總共 0.6MB。
> - 快照：9 張共 **5.3MB** 磁碟。如果九張都解碼留在記憶體會是 **112.8MB**，
>   實測額外只有它的 **0.5%** —— D10（只存檔名）真的生效，不是文件上的聲明。
> - renderer：1 個分頁時 2 個（含 CEF 的 spare），10 個分頁（9 個休眠）仍然
>   2 個。這是「引擎真的走了」的獨立證據，與上面那個總數無關。
> - C 相位的 10 分鐘內漂移 **−2.0MB**（穩定、略回落），所以「`B−C` 因為 C 較晚
>   量而低估」的誤差上限小於 1MB。
> - 量法與判定抽成純函數 `G5Budget`（16 條單元測試：30–60MB、漂移令最壞情況
>   超標、負差值、五個前提失敗分支）；跑法 `./scripts/g5-test.sh`（三相位、
>   每相位靜置 10 分鐘，約 35 分鐘）。
>
> **同一次實測還有 30 分鐘的 soak（十個真站、休眠循環：門檻 60 秒、每 45 秒
> 輪換）：**
>
> - 46 次休眠、38 次還原、**放手 0**、**前台分頁被休眠 0**（取樣 122 次也
>   沒有見過一次「前台不是引擎」）、0 崩潰／0 主執行緒卡頓／0 新 crash、
>   網址跑掉 0、休眠分頁冇快照 0。記憶體峰值 1.96GB → 結束 538.8MB。
> - **主進程的趨勢才是這次的重點。** 修好「還原之後 overlay 那一層沒有拆」
>   之前：139.7 → 709.9MB，**線性**（十次還原 = +450MB，每次 +45MB）。
>   修好之後：144 → 166–176MB，**持平**（每次 +0.20MB）。
> - 而 soak 原本的判定（峰值對 5 分鐘基線）對這件事**完全看不見** —— 它的
>   峰值在開頭（十個站全活著），於是「+0.0%」。看見線性洩漏的是**趨勢**，
>   不是同一條算式的門檻。




---

### 8.7 系統開啟網址（預設瀏覽器）

- `Info.plist` 宣告 `http`／`https`（`LSHandlerRank = Default`）與 `public.html`（`Alternate`）。
  **只宣告、不搶**：`LSHandlerRank` 影響的是候選排序，不是「自動變成預設」。
  改使用者的預設瀏覽器是使用者的決定，程式不會代做。
- **一條入口**：`application(_:open:)`。`open -a Scope <url>` 送的是 LaunchServices 的
  「open URLs」事件（`odoc`／`GURL` 由 AppKit 轉成同一個方法），冷、暖啟動都走這裡，
  再交給 `OpenURLRouter`。
  `NSAppleEventManager` 的 `kAEGetURL` **不是**一條路：C5 實作過並量到呼叫次數 **0**，
  而分頁照樣開對 —— 已刪除。留著死路徑的代價是令人以為「handler 壞了」是一個可能的
  故障點（見 M1.5 §8 C5 發現 2）。
- 決策是純函數（`OpenURLPolicy`）：**唯一一個未動過的 `about:blank` 分頁會被換掉**，
  其餘一律開新分頁；`javascript:`／`data:` 之類不接。
- 冷啟動時 `GURL` 會在視窗出現之後約 **34ms** 才到（實測），所以「先建空白分頁、
  再換掉」這一步是不可避免的 —— 但**不會留下第二個分頁**，也不會多一次網絡載入
  （被換掉的是本機 `newtab.html`）。
- 未簽名的 app 不會被 LaunchServices 自動重讀 `Info.plist`，所以 `build-app.sh --register`
  要跑 `lsregister -f`；否則「宣告了但系統見不到」，而 `plutil` 看起來一切正常。
- 這一節沒有做的：`mailto:` 等外部 scheme 的轉交、`LSHandlerRank` 在簽名 app 下的行為差異
  （ad-hoc 簽名足以被列為候選，M5 簽名之後要再驗一次）。

### 8.8 拖放與多視窗

- **誰是放置目標是分工，不是重複登記**：
  - 分頁列（我們）：登記 `public.url`／`public.file-url`／`public.utf8-plain-text`，
    接受外部拖放 → 開分頁（走 `OpenURLPolicy` 的同一條政策：唯一空白分頁可換、去重）。
  - 內容區（Chromium）：**我們不登記任何型別**。`WebContentsViewCocoa` 本身已經是
    放置目標（`public.file-url`／`public.url`／`public.utf8-plain-text` 都已登記），
    檔案拖到 `<input type=file>`、URL 拖到頁面（同分頁導航）都由它處理。
    在容器上再登記一次會蓋在它之上，把 file input 的 drop 整條偷走 ——
    所以「容器必須沒有登記型別」是一條斷言，不是一句註解。
- 拖什麼進來才算數（`DroppedPayload`）：真 URL > `file://` > 純文字（**只有本身解析成
  網址才算**，`.search` 一律拒絕）。`javascript:`／`data:`／`mailto:` 不接。
  拒絕時把原因記在 `lastDropRejection` —— 「拖過來沒有反應」在畫面上沒有痕跡。
- **tab 拖出成新視窗＝選項 A**：CEF 的 browser 綁在建立時的 `CefWindowInfo`，不能換視窗，
  所以新視窗開同一個 URL、原 tab 關掉，**back/forward、scroll 位置、表單內容都會失去**，
  UI 上不假裝保留。判定在 `TabDragOut.decide`：取消、已被分頁列接受、沒有可開啟的網址、
  放手點在任何可見 Scope 視窗內（8pt 容差）→ 一律不開。
- **多視窗的會話**：`WindowManager` 長期持有所有 window controller（`NSWindow` 不持有它，
  否則新視窗一閃就消失）。只有 **primary** 讀寫 `session.db`；拖出來的新視窗（secondary）
  完全不碰 —— `session_tabs` 沒有「視窗」這一維，兩個都寫會互相覆蓋，使用者下次啟動
  就少一批分頁。多視窗的會話要加 `window_id` 欄，那是 M1.5 之後的事。
- 拖走**最後一個**分頁 → primary 關窗（app 不退出：`applicationShouldTerminateAfterLastWindowClosed`
  是 `false`）。Dock 圖示再按一下，`ensureVisible()` 會先補一個新分頁才顯示 ——
  一個「有視窗、沒有分頁、也沒有選單可以救」的瀏覽器（⌘T 要視窗的 responder chain）
  是不可接受的狀態，所以這兩件事是同一條斷言組。

### 8.9 服務與分享（C7）

**服務（別的 app 把選取的東西交給我們）**

- 三處必須一致，否則服務**會出現在選單裡、按下去毫無反應**（沒有 log、沒有錯誤）：
  1. `Info.plist` → `NSServices` 的 `NSMessage`（`openURLFromService`）
  2. 實作的 selector（`openURLFromService:userData:error:`，在 `AppDelegate`）
  3. `NSPortName` == `CFBundleName`（服務提供者是用 bundle 名註冊的）
- `NSSendTypes` 決定**收得到哪幾種選取**：`public.url`（Safari 選連結）、
  `public.utf8-plain-text`（TextEdit 選字）、`NSStringPboardType`（舊 app）、
  `public.file-url`（Finder 選檔案）。少一個型別，對應的選取就不會出現我們。
- `NSApp.servicesMenu` 存在才有「服務」子選單（內容由 AppKit 每次開啟前填）。
- 判斷在 `ServiceURLs.extract`（純函數、有單元測試）：**逐行**看、只留本身解析成網址的
  那些（`.search` 一律拒絕 —— 服務不是搜尋框）、走 `OpenURLPolicy` 白名單、去重、
  上限 20 條（選取一整份清單不應該一秒叫出幾百個 renderer）。
- 次序：拿到任何**型別正確的網址**之後就不再讀純文字。有些 app 同時放網址與標題，
  兩者都餵進去，一個叫 `example.com` 的標題會變成第二條網址。
- 失敗要回錯誤字串（系統會顯示 alert）：靜靜不做，使用者只會覺得壞了，
  而我們連一個可以查的字串都沒有。

**分享（這一頁）**

- **不用 `NSSharingServicePicker`**。計劃寫的是它，實作也照做了，但實測它在本機
  完全畫不出任何視窗：`show(relativeTo:of:preferredEdge:)` 在 0.06–0.5s 後返回，
  期間全系統視窗清單（CGWindowList，含其他進程）一個都沒增加；同一個進程裡
  普通的 `NSMenu.popUp` 卻畫得出（layer=101，對照組）。最小 AppKit 程式、
  有 bundle id 的 .app、app 在前台且 key window —— 全部一樣。
  交一個「按了冇反應」的分享就是 C1 那個投訴的翻版，所以改成自己彈 `NSMenu`：
  - 第一項是我們自己的「拷貝連結」（系統服務清單裡沒有這個，而它最常用，
    也最容易被完全驗證：寫 pasteboard 再讀回來）。
  - 其餘是系統的服務，由 `NSSharingService.sharingServices(forItems:)` 取得並以
    `canPerform` 過濾 —— 清單隨使用者裝的 app／登入的帳號改變，不寫死。
  - 代價：`sharingServices` 在 macOS 13 被標為 deprecated（`standardShareMenuItem`
    在未放進選單前 `submenu` 是 nil，拿不到清單）。這是專案裡唯一的 deprecation
    警告，是刻意的；若將來它消失，退化為「只有拷貝連結」而不是功能整體消失。
- items 的形狀（`SharePayload`）：網址一定在；標題只有**非空且與網址不同**時才加
  （空字串會變成選單裡一格空白）。`about:blank`／`javascript:` 不能分享 ——
  選單項目灰掉，而不是彈一個空的。
- 錨點：網址欄左下角（＝「這一頁」在畫面上的位置）。用 contentView 會令選單從
  視窗正中央彈出來。

## 9. 符號與 trace 環境（G4）

### 9.1 兩個 build 並存

| Build | 用途 | 設定 |
|---|---|---|
| `out/Release` | 出貨 | `is_official_build=true`、`is_component_build=false`、`symbol_level=0/1` |
| `out/Debug-component` | 調查 | `is_debug=false`、**`is_component_build=true`**、`symbol_level=1`、`dcheck_always_on=true` |

**為什麼是 component build**：全量 static build 改一行要等 40 分鐘，你會因此停止調查。Component build 增量連結幾分鐘。工具慢過好奇心 = 工具冇人用。

> ⚠️ **環境前提（2026-10-25 實測）**：CEF 自 build 需要**完整 Xcode**，`automate-git.py` 在只有 Command Line Tools 的機器上無法工作。目前這部機只有 CLT（Swift 6.0.3 / SDK 15.2）。M0–M3 不受影響，但 **M4 開始前必須安裝 Xcode**（~45GB）。另：CLT 環境沒有 XCTest，測試一律用 Swift Testing（`import Testing`）。

`symbol_level=2` 只在需要在 lldb 逐行 step 時才開（半天 build，之後每次改動都很慢）。

### 9.2 工具鏈

- **Instruments**：Time Profiler、Allocations、VM Tracker、Energy Log、Metal System Trace。
- **Perfetto**：`chrome://tracing` 的 trace JSON，categories 見 §6.1。
- **`sample`**：快速抓一個不 responsive 的 renderer 的 stack。
- **lldb**：`Debug-component` build 下 attach 到 renderer 子進程。
- ❌ **唔好用 DTrace**。macOS SIP 下限制嚴重，網上九成教學會失敗。

### 9.3 升級規則（寫進 `docs/decisions/`，並在 UI 提示）

> 先睇 L1 面板 → 唔夠就 L2 trace → 仲唔夠才入 L3 符號 build + lldb。**唔准跳級。**

理由：你會為咗答一個 DevTools 五分鐘答得到的問題 rebuild 四個鐘。這條規則係保護你自己。

---

## 10. 里程碑與退出條件

| 里程碑 | 內容 | 退出條件（可驗證） |
|---|---|---|
| **M0 骨架** | AppKit window、tab strip、⌘K palette、stub content view，**無 CEF** | `swift build` + `scripts/build-app.sh` 出得到可跑的 `.app`；10 個 tab 可開關、可拖放排序 |
| **M1 接上 CEF** ✅ 2026-11-01 | 官方 CEF binary、windowed、導航、上下頁、omnibox | 連續瀏覽 10 個真實網站 30 分鐘無 crash；⌘L／⌘T／⌘W 全部正常；中文輸入法在輸入框正常（候選字窗位置正確） |
| **M1.5 T1 收尾** ✅ 2026-11-09 | C1 動作通道（`OnBeforePopup` + 右鍵）、C2 find bar、C3 下載、C4 會話恢復、C5 預設瀏覽器、C6 拖放、C7 Services／Share | 回歸由 74 → **170** 條全綠；每個新斷言都做過「改壞會紅」；30 分鐘 soak 無泄漏；啟動中位數 **571–626ms**（預算 900）；T1 的 13 個 checkbox 全部 `[x]`（tab 拖出按選項 A，代價寫在 §8.8） |
| **M2 觀測 v1** ⚠ 2026-11-05（功能完成；**Chrome 對照未達成**） | L1 面板、per-tab CPU／RSS／網路、匯出報告 | 在 3 次點擊內指出「邊個 tab 食最多 CPU 同邊個 origin 主導」；對一個真實的重網站，歸因結果與 Chrome Task Manager 差距 < 20% |
| **M3 休眠 + 會話** ✅ 2026-11-15 | §5.5、§8.2 | G5 達成：9 個休眠分頁的額外記憶體 **0.6MB**（每個 0.07MB，門檻 30MB／3MB，見 §8.6 第六次）；還原到可互動中位數 **39ms**（10 次，本地頁）；重啟後 tab 全部恢復、只有 active 載入，`scroll_y` 一併恢復；守衛誤判 **0 次**（七組對照 ＋ 30 分鐘含休眠循環 soak：46 次休眠、38 次還原、放手 0、前台分頁被休眠 0）；30 分鐘 soak 0 崩潰／0 主執行緒卡頓／0 新 crash。期間修好一個每次還原 +45MB 的記憶體洩漏。**已知限制**（跨來源 iframe 播放器、WebAudio、`contenteditable`、只讀主 frame 捲動、最後 300ms 的位置）列在 §5.5 末段 |
| **M4 符號** | 自 build + `Debug-component`、trace → source line | 在 profile 中由一個 > 200ms 的 layout 追到 `third_party/blink/renderer/` 具體檔案行號 |
| **M5 分發**（僅產品路線） | 簽名、公證、更新 | 在乾淨機器上雙擊可開；自動更新可從 N-1 升到 N |

**M0 與 M1 之間唔可以跳。** 先在無 CEF 的情況下把殼做到「像一個 Mac app」，再接引擎。反過來做，你會永遠停在「一個 CEF demo 加幾個按鈕」。

---

## 11. 風險登記

| 風險 | 影響 | 緩解 |
|---|---|---|
| CEF macOS API 落後／文件稀疏 | 卡在奇怪的整合 bug | M1 第一個 spike 就係「NSApplication 子類 + 外部消息泵」；預留 3 日 |
| 外部消息泵與 AppKit run loop 衝突 | 輸入延遲、卡頓 | 早期用 signpost 量測；必要時降級到 `CefRunMessageLoop` 模式隔離 |
| 中文 IME edge case | 打字體驗破壞 | windowed 模式（§5.3）；M1 驗收明確要求測 IME |
| 歸因錯了（PID ≠ tab） | G3 直接失效 | §6.3 按 frame/origin；M2 用 Chrome Task Manager 對照 |
| 想去 fork Blink | 維護地獄 | §5.4 + 硬性「不改源碼」 |
| 「順手 rebuild」成癮 | 生產力歸零 | §9.3 升級規則 |
| 版本升級漂移 | build 唔起 | pin 配對 + `build-cef.sh` 第一日寫好（§12） |

---

## 12. 第一日就要做的兩件「唔用」的事

1. **`scripts/build-cef.sh` 寫好但唔跑。** 包 `automate-git.py` + 我們決定的 `GN_DEFINES`。它的價值不是今天用到，是「未來某日你決定要符號時，唔需要重新研究三個鐘」。
2. **`docs/decisions/` 開好。** 每次架構級決定一篇，格式：背景／選項／決定／代價。本文件 §5.3、§5.4 的內容應該拆成前兩篇 ADR。

---

## 13. 待決問題（Open Questions）

1. **自用 or 產品？** 影響：簽名／公證／自動更新（M5）、Widevine 與 H.264 授權、Chromium 商標合規。**不影響**架構選擇。
2. **要唔要成為系統預設瀏覽器？** 影響 `Info.plist` 與首次啟動引導，不影響架構。
   **2026-11-07（M1.5 C5）**：已實作「可以被選為預設」與「接受系統開啟網址」；
   仍然未決定的是「要不要在首次啟動時主動問使用者」。目前預設瀏覽器維持 Safari。
3. **多 profile 是否 v1 需要？** 目前假設單 profile。
4. **垂直 tab 是否核心？（** 若係，tab strip 的資料結構由第一日就要支援排序持久化。）
5. **現有已寫的部分要唔要併入？** 如果已有的程式碼在某個 stack 上，需要一次「留或棄」的評估，唔好兩邊同時維護。

---

## 14. 詞彙

- **CEF**：Chromium Embedded Framework。libcef 把 Chromium 的 browser process 邏輯包成可嵌入的庫。
- **windowed / OSR**：CEF 兩種渲染模式。前者由 Chromium 直接畫入原生 view（保留系統 IME）；後者離屏渲染再由宿主合成。
- **site isolation / OOPIF**：Chromium 把跨 site 的 iframe 放進獨立 renderer process 的安全機制，令「一個 tab 一個 process」不成立。
- **Perfetto**：Chromium 的追蹤格式與 UI（`chrome://tracing` 的後繼）。
- **component build**：把 Chromium 拆成一堆 shared library，換取極快的增量連結，代價是執行較慢。
