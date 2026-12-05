# M4 — Agent Co-View & Daily-Driver Baseline

> 狀態：**已完成（2026-12-06）** — M1 (`3f06d99`)、M2 (`75afa92`)、M3 (`fa1008f`) 全數落地，477 單元測試全過，`build/Scope.app` 已打包。
> 前置：M3 完成（404 單元測試／268 回歸／G5 0.6MB 休眠／還原 39ms）
> 取代：原 [M4.md](M4.md)（140GB 自 build Chromium 符號計劃暫停）

## 目標

讓 Scope 成為「即使功能陽春，日常開發與研究也會優先打開它而不是 Safari/Chrome」的原生瀏覽器：

1. **補齊兩個日用底線缺口**：歷史記錄自動補全（`⌘L`）與原生 Chrome DevTools（`⌥⌘I`）。
2. **讓外部 AI Agent 直接共享你的瀏覽語境**：本機 `127.0.0.1` 認證 HTTP Bridge + 極簡 CLI（`scripts/scope-ctx`）。
3. **原生吸收 `tools/ui-pin-vite`（原 `mvp`）**：任何網頁按 `⌥⇧I` 指元素／框區域，用 Scope 真實視窗像素截圖取代 `html-to-image`，支援 Agent 回寫 `done` + `note` 雙向更新。

## 架構紅線

- **零新增第三方依賴**：繼續只用 Foundation / AppKit / SQLite3 / Network.framework / CEFKit。
- **不擴大既有巨型檔案**：`BrowserWindowController.swift`（2,748 行）與 `ScopeBrowserView.mm`（1,773 行）只加極薄接線，所有新邏輯放獨立模組與檔案。
- **本機 Bridge 安全邊界**：只綁 `127.0.0.1`、檢查 `Host` header（阻擋 DNS rebinding）、使用 `0600` 權限隨機 Bearer Token（`~/.config/scope/bridge-token`），且只暴露頁面語境讀取與 Pin 狀態更新，不暴露任意 JS 執行端點。

---

## Milestone 1：日用底線（歷史補全 + DevTools）

1. **SQLite 歷史記錄（Schema v2 → v3）**
   - `SessionStore` 新增 `history(url TEXT PRIMARY KEY, title TEXT NOT NULL, visit_count INTEGER NOT NULL, last_visited REAL NOT NULL)`，遷移前維持 `.bak` 備份習慣。
   - 新增純 Swift `HistoryRanker`（prefix / substring + frecency 排序），附完整單元測試。
   - 導航完成／標題更新時記錄 `http://`、`https://` 歷史（忽略 `about:`、`file:`、內部頁）。
   - `OmniboxView` 新增純浮層候補清單（最多 6 筆，`↑`/`↓`/`Enter`/`Esc`，不觸發 CEF resize）。
2. **原生 Chrome DevTools（`⌥⌘I`）**
   - `ScopeCEF.h` / `ScopeBrowserView.mm` 暴露 `showDevTools`（呼叫 `CefBrowserHost::ShowDevTools` 開獨立視窗）。
   - 經 `ContentSurface` → `CEFSurface` 接到主選單 `⌥⌘I` 與頁面右鍵選單「檢查元素」。

**驗收**：`swift test --disable-sandbox` 全過；`swift build --disable-sandbox` 乾淨；實機 `⌘L` 歷史補全與 `⌥⌘I` DevTools 正常。

---

## Milestone 2：本機 Live Context Bridge（Agent 隻眼）

1. **Console Error + 失敗 Network 收集**
   - `ScopeBrowserView.mm` 於 `OnConsoleMessage` 收集 warning/error（排除 `SCOPE:` 內部訊息），每 tab 保留最近 50 條 ring buffer。
   - 複用 `ResourceLedger` 抽出 `httpStatus >= 400` 或失敗請求。
2. **`AgentBridgeServer`（`Network.framework` `NWListener`，`127.0.0.1:19222`）**
   - 嚴格驗證 `Host` header + `Authorization: Bearer <token>`（token 存於 `~/.config/scope/bridge-token`，權限 `0600`）。
   - `GET /tabs`：所有分頁（`id`, `title`, `url`, `isActive`, `isHibernated`, `scrollY`）
   - `GET /active`：當前 tab 資訊 + 反白選取文字 + `scrollY` + 乾淨頁面正文
   - `GET /active/errors`：最近 JS console errors + 失敗 network requests
   - `GET /active/screenshot`：透過 `SnapshotCapture` 即時回傳真實 PNG
3. **CLI（`scripts/scope-ctx`）**
   - 自動讀取 token，`scope-ctx tabs|active|errors|screenshot` 輸出低 token 摘要。

---

## Milestone 3：瀏覽器原生「指 / 框」Pin 模式（`⌥⇧I`）

1. **`PinStore`（兼容 `tools/ui-pin-vite` `pins.jsonl` 格式）**
   - 預設存於 `~/Library/Application Support/Scope/Default/pins/`，支援 `origin → 專案路徑` 映射寫入 `<repo>/.ui/pins.jsonl` 與 `.ui/shots/`。
2. **原生注入 Overlay（`⌥⇧I`）**
   - 任何網頁皆可指元素／框區域；有 `data-src`（例如搭配 `tools/ui-pin-vite/plugins/stamp.js`）自動帶 `file:line:col`，否則帶 selector + 鄰近文字 + computed styles。
   - 頁面 → Scope 複用 `OnConsoleMessage`（`SCOPE:PIN:<json>`）；Scope → 頁面透過 `evaluateJavaScript` 即時同步 `done` 狀態。
3. **像素級局部截圖**
   - `SnapshotCapture` 新增 `captureCrop(...)` 由真實視窗像素裁切，取代 `html-to-image`。
4. **Bridge 雙向介面**
   - `GET /pins`（支援 `?status=open&url=...`）
   - `PATCH /pins/:id`（更新 `status` + `note` 並即時重繪頁面 pin）。

---

## Milestone 4：收口與打磨

- 清理剩餘 compiler warnings，確保 `swift build` + `swift test` 乾淨。
- 打包 `build/Scope.app` 完成實機驗收。
