# M7 — Agent-Native DevTools & Website Observability

> 狀態：**進行中（2026-12-09）**
> 前置：M6 + FSD 完成（`v0.3.0`，55 suites / 600 tests）

## 目標

把 Scope 升級為真正「高透明度」的 Website 開發與除錯工作台——除了人類隨時可用的原生 Chrome DevTools（`⌥⌘I`）與 `⌥⇧I` UI Pin 之外，讓 AI Agent 直接透過 CEF 內建 CDP 管道取得同等級的觀測與診斷能力，**不再需要人類打開 Chrome DevTools 複製 Console / Network / CSS 資訊**：

1. **動作自動報錯（Delta Diagnostics）**：每次 `click` / `type` / `press` / `nav` / `reload` 結束後，若頁面期間冒出新的 JS error / unhandled rejection / 失敗網路請求，直接附帶在動作結果中。
2. **CDP Console 與 Network Inspector**：透過 `CefDevToolsMessageObserver`（背景執行，不彈 DevTools 視窗）收集完整 Call Stack、`console.log`（按需查詢）、以及網路請求列表與 Request/Response Body（自動脫敏敏感 header 與 query 參數）。
3. **工具列極簡錯誤徽章（Toolbar Error Pill）**：人類在 Scope 操作網站時，只要當前分頁出現 JS error 或失敗請求，工具列顯示低干擾 `⚠ N` 徽章（無錯時隱藏），點擊即開原生 DevTools。
4. **版面診斷、網站體檢與狀態摘要（M2）**：`inspect`（box model + computed styles + parent chain + 遮擋 hit-test）、`audit`（Web Vitals + Long Tasks + 橫向溢出 + 壞圖 + Scope 自身 CPU/RSS/流量 + 錯誤總數）、`storage`（唯讀脫敏的 localStorage / sessionStorage / cookie 摘要）。

## 架構紅線

- **零新增第三方依賴**：繼續只用 Foundation / AppKit / Network.framework / CEFKit。
- **不擴大既有巨型檔案**：純 Swift 領域模型、CDP JSON 解析、脫敏與環形緩衝全部放進 `Sources/Browser/`（不開 CEF 即可完整單元測試）；`ScopeBrowserView.mm` 與 `BrowserWindowController.swift` 只加極薄接線。
- **安全與隱私邊界**：
  - 不開任意 JS `eval` 端點。
  - Network headers 自動遮蔽 `Authorization`、`Proxy-Authorization`、`Cookie`、`Set-Cookie`、`X-Api-Key`、`X-Auth-Token` 等敏感欄位；URL 敏感 query key（`token`、`key`、`secret`、`password`、`auth`、`code`、`session`、`sig`、`jwt`）自動遮蔽。
  - Response / Request body 上限 `16 KB`（截斷標註 `truncated: true`）；每分頁上限 `100` 條 console 與 `100` 條 network 記錄；CDP `Network.enable` 設固定緩衝上限（`maxTotalBufferSize: 2_097_152`, `maxResourceBufferSize: 262_144`），確保不破壞 G5 休眠與記憶體紀律。

---

## Milestone 1：動作自動報錯 + CDP Console/Network Inspector + 工具列錯誤徽章

1. **純 Swift 領域模組（`Sources/Browser/DevToolsStore.swift`）**
   - `DevToolsRedaction`：header 脫敏、URL query 脫敏、UTF-8 16KB 截斷。
   - `DevToolsConsoleEntry`（含 `seq`, `level`, `message`, `source`, `line`, `column`, `stack`, `isException`, `timestamp`）與 `DevToolsNetworkEntry`（含 `seq`, `id`, `cdpRequestID`, `method`, `url`, `type`, `status`, `statusText`, `mimeType`, `durationMS`, `encodedBytes`, `failed`, `errorText`, `requestHeaders`, `responseHeaders`, `hasPostData`, `timestamp`）。
   - `CDPMessageParser`：解析 `Runtime.exceptionThrown`、`Runtime.consoleAPICalled`、`Network.requestWillBeSent`、`Network.responseReceived`、`Network.loadingFinished`、`Network.loadingFailed`。
   - `TabDevToolsStore`：每分頁 100 條 ring buffer、單調遞增 `seq`、支援 `deltaErrors(for:sinceConsoleSeq:sinceNetworkSeq:)` 與 `errorCount(for:)`、導航開始與分頁關閉時清理。
2. **CEF CDP 薄橋接（`ScopeCEF.h` / `ScopeBrowserView.mm` / `ContentSurface.swift` / `CEFSurface.swift`）**
   - 於 `OnAfterCreated` 註冊 `CefDevToolsMessageObserver`（`OnBeforeClose` 釋放 `CefRegistration`），自動發送 `Runtime.enable` 與帶緩衝上限的 `Network.enable`。
   - 轉發 `Runtime.*` / `Network.*` CDP 事件到 Swift，並暴露 `executeDevToolsMethod(method:paramsJSON:timeout:completion:)` 供按需呼叫 `Network.getResponseBody` 與 `Network.getRequestPostData`。
3. **動作自動附帶新增錯誤（`AgentContextProvider+Act.swift` + `BridgeHTTP.swift`）**
   - `act()` 執行前記錄 `(consoleSeq, networkSeq)`，動作完成並經短暫 settle（`150ms`；`wait`／`scroll` 不額外加延遲）後附上 `newErrors`（僅在有新增錯誤時非空）。
4. **Bridge 端點（`AgentBridgeServer.swift` → `m7-m1`）**
   - `GET /tabs/:id/console`（及 `/active/console`）：支援 `?level=error|warn|all&limit=N`。
   - `GET /tabs/:id/network`（及 `/active/network`）：支援 `?failed=1&filter=<substr>&limit=N`。
   - `GET /tabs/:id/network/:reqId/body`：透過 CDP 取回 body，脫敏與截斷後回傳。
   - `GET /tabs/:id/errors`（及 `/active/errors`）：向後相容地帶出 stack trace。
5. **工具列極簡錯誤徽章（`NavigationToolbarView.swift` + `BrowserWindowController.swift`）**
   - 當前分頁有錯誤時顯示 `⚠ N`（無錯時隱藏、不佔空間），點擊直接開啟該分頁的原生 DevTools（`showDevTools()`）。
6. **CLI（`scripts/scope-ctx`）**
   - 新增 `console`、`net`、`net-body` 指令；動作輸出自動顯示 `⚠ new errors:` 區塊；更新 `--help`。

**驗收**：`swift test --disable-sandbox` 全過（含紅線脫敏、CDP 解析、delta 計算、Bridge 路由單元測試），0 新增 warnings。

---

## Milestone 2：版面診斷（`inspect`）+ 網站體檢（`audit`）+ 狀態摘要（`storage`）+ Skill/文檔

1. **元素版面診斷（`Sources/Browser/PageInspectScript.swift` + `GET /tabs/:id/inspect`）**
   - 支援 `@eN` 或 CSS selector，回傳 bounding box、box model、關鍵 computed styles（`display` / `position` / `flex` / `grid` / `z-index` / `overflow` / `opacity` / `visibility` / `color` / `backgroundColor` / `font`）、parent chain、以及中心點 hit-test 遮擋檢查（`coveredBy`）。
2. **一鍵網站體檢（`Sources/Browser/PageAuditScript.swift` + `GET /tabs/:id/audit`）**
   - 結合頁面 Performance API（`DOMContentLoaded`、`load`、`FCP`、`LCP`、`CLS`、Long Tasks）、DOM 健康度（節點數、橫向溢出 `scrollWidth > clientWidth`、壞圖 `naturalWidth === 0`、缺 `alt` 圖片、無標記空按鈕）、Scope 現有 `ResourceLedger` 的分頁 CPU%/RSS/流量，以及當前錯誤計數。
3. **Storage / Cookie 唯讀摘要（`GET /tabs/:id/storage`）**
   - 列出 `localStorage` / `sessionStorage` key 與位元組數，以及透過 CDP `Network.getCookies` 取得的 cookie 名稱、domain、path、`httpOnly`、`secure`、`sameSite`、`expires`（值預設遮蔽）。
4. **CLI、Skill 與文件同步**
   - `scripts/scope-ctx` 新增 `inspect`、`audit`、`storage` 與 `--help` 更新。
   - 更新 `skills/scope-browser/SKILL.md` 與 `README.md`，將 M7 完整寫入 Agent 除錯標準流程。
   - 重打包 `build/Scope.app` 並以本機測試頁完成實機 E2E 驗證。
