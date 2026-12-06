# M5 — First-Class Browser Use（Autopilot Tabs + 原生操作）

> 狀態：**已完成（2026-12-06）** — M1 (`8185cff`)、M2 (`d41c3bd`)、M3 全數落地，538 單元測試全過，實機 `build/Scope.app` E2E 自驗（含背景分頁中文／emoji 輸入＋點擊＋截圖＋release 409 攔截）全過。
> 前置：M4 完成（`v0.1.0`，490 單元測試全過，Agent Co-View 只讀 Bridge + 原生 Pin 落地）

## 目標

把 Scope 從「Agent 只可旁觀（Co-View）」推進到「人機同座、權限清晰、Agent 為 First-Class 使用者的原生瀏覽器」：

1. **Autopilot（Handover / Takeover）席位模型**：每個分頁明確區分 `manual`（人類駕駛）與 `autopilot`（Agent 駕駛），並記錄分頁來源 `user` / `agent`。
2. **背景獨立席位與多分頁定址**：Agent 可在背景開啟自己的 Autopilot 分頁並完成載入／讀取／錯誤收集，不打斷人類當前分頁；人類亦可隨時把當前分頁 Handover 給 Agent，或一碰畫面／按 `Esc` 即刻 Takeover。
3. **低 Token 互動快照（`@e1`）＋ CEF 原生輸入原語**：不倒整棵 DOM、不開放任意 `eval`，只暴露結構化動作並經 CEF 原生事件派發，讓 Agent 可以完整自驗自己開發的 Web App。

## 架構紅線

- **零新增第三方依賴**：繼續只用 Foundation / AppKit / SQLite3 / Network.framework / CEFKit。
- **不膨脹既有巨型檔案**：`BrowserWindowController.swift` 與 `ScopeBrowserView.mm` 只加極薄接線，新邏輯放獨立檔案。
- **硬性安全邊界**：
  - 維持 M4 M2/M3 所有 HTTP 安全檢查（僅綁 `127.0.0.1`、拒絕任何 `Origin`、嚴格 `Host` 白名單、常數時間 Bearer token、拒絕 `Transfer-Encoding`、明確 per-route method 白名單）。
  - **所有分頁寫操作只准對 `control == .autopilot` 執行**；對 `manual` 分頁操作一律回 `409 Conflict`（絕不靜默劫持人類分頁）。
  - `POST /tabs` 與 `navigate` 只允許 `http://`、`https://`（及 `POST /tabs` 的 `about:blank`），拒絕 `file://`、`javascript:`、`data:`。
  - `DELETE /tabs/:id` 只允許關閉 `origin == .agent && control == .autopilot` 的分頁（不可關閉人類分頁或已被人類 Takeover 的分頁）。
  - 不暴露任意 JS `eval` 端點。

---

## Milestone 1：Autopilot 席位機制 ＋ 多分頁定址 ＋ Handover / Takeover UI

1. **純資料模型（`Sources/Browser/`）**
   - 新增 `TabControl`（`.manual` / `.autopilot`）與 `TabOrigin`（`.user` / `.agent`），掛在 `TabModel` 上並由 `TabStore` 管理狀態切換與通知。
   - `HibernationPolicy` / 休眠判斷保護 `autopilot` 分頁不被自動休眠。
   - `BridgeHTTP.swift`：
     - `BridgeTabInfo` 新增 `control`（`"manual" | "autopilot"`）與 `origin`（`"user" | "agent"`）。
     - 擴充 `BridgeHTTPParser` 與 `BridgeSecurity` 支援 `POST`（帶嚴格 `Content-Length` JSON body，上限沿用 16 KB）與 `DELETE`（無 body），嚴格按路由白名單放行。
     - 新增路由：
       - `POST /tabs`：body `{"url": "...", "background": true|false}`（預設 `url = "about:blank"`、`background = true`），回傳 `201 Created` + `BridgeTabInfo`。
       - `DELETE /tabs/:id`：只准關 `origin == .agent && control == .autopilot` 的分頁，回傳 `200 {"ok": true, "id": "..."}`。
       - `POST /tabs/:id/release`：Agent 主動交還控制權（`control = .manual`），回傳 `200` + `BridgeTabInfo`。
       - `GET /tabs/:id`：讀取指定分頁語境（與 `/active` 同形狀）。
       - `GET /tabs/:id/errors`：讀取指定分頁的 console + network 錯誤。
       - `GET /tabs/:id/screenshot`：指定分頁為 active 時回傳 PNG；非 active 時明確回 `409 Conflict`（不靜默搶焦點）。
     - 同步更新 `BridgeHealth.version` 為 `"m5-m1"`。
2. **背景分頁即時掛載（`Sources/Shell/`）**
   - `ContentContainerView` 新增 `installHidden(tab:)`：Agent 在背景建立分頁時，將 surface view 以 `isHidden = true` 掛進容器，觸發 CEF `viewDidMoveToWindow` → `CreateBrowser` 立即在背景載入。
   - `AgentContextProvider` 實作多分頁讀取與 Autopilot 分頁建立／關閉／釋放。
3. **視覺與即時 Takeover（`Sources/Shell/`）**
   - `TabStripView`：Autopilot 分頁顯示清楚的 accent 指示點／細邊框與工具提示，一眼辨識哪個分頁由 Agent 駕駛。
   - `NavigationToolbarView`：右側新增 **Handover / Takeover** 切換按鈕（`steeringwheel` 或 `cpu` SF Symbol，Autopilot 時高亮 accent 並更新 tooltip）。
   - **即時 Takeover**：當前景分頁處於 `autopilot` 狀態，人類在內容區按下滑鼠或按 `Esc`（在 `ScopeApplication.sendEvent` / 視窗層攔截，不影響工具列切換鈕與 CEF 內部合成事件），立即切回 `manual`。
4. **測試**
   - 新增單元測試覆蓋 `TabStore` 控制權切換、URL scheme 白名單、`BridgeHTTPParser` / `BridgeSecurity` 對 `POST`/`DELETE` 的嚴格校驗、`409` 控制權拒絕、`DELETE` 權限邊界、多分頁讀取與釋放。

---

## Milestone 2：互動元素快照（`@e1`）＋ CEF 原生輸入原語

1. **互動快照（`GET /tabs/:id/snapshot`）**
   - 獨立純邏輯模組 `Sources/Browser/PageSnapshotScript.swift`：抽取頁面可見互動元素（`a`, `button`, `input`, `textarea`, `select`, `[role=button|link|textbox|checkbox|tab|menuitem]`, `[contenteditable]`），分配穩定本次快照 ID `@e1`…`@eN`，帶回 tag、role、label/text、value/placeholder、checked/disabled、視口座標與是否可見。
2. **結構化動作原語（`POST /tabs/:id/act`）**
   - 只准對 `control == .autopilot` 執行（否則 `409`）。
   - 支援：`navigate`（`http`/`https`）、`reload`、`back`、`forward`、`click`（`@eN`）、`type`（`@eN` + `text` + 可選 `clear`）、`press`（白名單按鍵：`Enter`, `Tab`, `Escape`, `Backspace`, `ArrowUp/Down/Left/Right`, `Space`）、`scroll`（`dx`, `dy` 或 `@eN` into view）、`wait`（上限 5s）。
3. **CEF 原生事件派發 + 視覺反饋**
   - `ScopeCEF.h` / `ScopeBrowserView.mm` 暴露薄介面呼叫 `CefBrowserHost::SendMouseClickEvent`、`SendKeyEvent`、`SendMouseWheelEvent`。
   - 每次 `click`/`type` 前將元素捲入視口並短暫閃過柔和光圈，讓旁觀者清楚看見 Agent 操作位置。

---

## Milestone 3：CLI 擴充 ＋ 實機端到端自驗閉環

1. 擴充 `scripts/scope-ctx` 新增 `open`、`close`、`release`、`read <id>`、`errors <id>`、`shot [id]`、`snapshot [id]`、`act`（以及快捷子指令 `click` / `type` / `press` / `scroll` / `nav` / `reload`）。
2. 實機打包 `build/Scope.app`，由 Agent 端到端自驗：開啟本機測試頁 → 背景 Autopilot tab 填表提交 → 檢查 `errors` 與截圖 → 驗證人類 `Esc` 即時 Takeover 阻擋後續寫操作。
