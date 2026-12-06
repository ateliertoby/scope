# Changelog

All notable changes to `scope` are documented in this file.

## [0.2.0] - 2026-12-07

### Added
- **First-Class Browser Use — Autopilot Handover / Takeover Model (`M5`)**:
  - Explicit per-tab `control` (`manual` / `autopilot`) and `origin` (`user` / `agent`) states in `TabModel` and `TabStore`, with automatic hibernation protection and a live cap of 8 concurrent Autopilot tabs (`429 Too Many Requests` when exceeded).
  - Background Autopilot tab mounting (`ContentContainerView.installHidden`) so agents can open, load, inspect, and drive their own tabs in the background without stealing human focus.
  - Visual Autopilot indicators in `TabStripView` (accent dot and border), a toolbar Handover / Takeover toggle button (`NavigationToolbarView`), and instant human takeover (`AutopilotTakeover`) on `Esc`, mouse click, middle-click, scroll wheel, or typing in the content area.
  - Hard safety boundary: all mutating endpoints strictly require `control == .autopilot` (returning `409 Conflict` on `manual` tabs), `DELETE /tabs/:id` only closes `origin == .agent && control == .autopilot` tabs, navigation enforces an `http://` / `https://` scheme allowlist, and no arbitrary JS `eval` endpoint is exposed.
- **Multi-Tab Authenticated Bridge (`127.0.0.1:19222`)**:
  - Extended `BridgeHTTP` and `AgentBridgeServer` with per-route `POST` / `DELETE` validation, `POST /tabs`, `DELETE /tabs/:id`, `POST /tabs/:id/release`, `GET /tabs/:id`, `GET /tabs/:id/errors`, and `GET /tabs/:id/screenshot` (returns `409` if the target tab is not foreground rather than silently stealing focus).
- **Low-Token Interactive Snapshot (`@eN`) & Structured Native Actions**:
  - `GET /tabs/:id/snapshot` (`PageSnapshotScript`) extracts visible interactive elements (`@e1`…`@e200`) with roles, labels, states, and viewport bounds while always redacting `<input type="password">` values.
  - `POST /tabs/:id/act` (`AgentContextProvider+Act`) executes structured actions (`navigate`, `reload`, `back`, `forward`, `click`, `type`, `press`, `scroll`, `wait`), scrolling target elements into view, flashing a subtle highlight ring, and re-checking Autopilot ownership before async dispatch so mid-flight human takeover aborts cleanly with `409`.
- **Expanded `scope-ctx` CLI & Global Agent Integration**:
  - Added `open` (background by default, `--foreground` optional), `close`, `release`, `read`, `snapshot`, `nav`, `reload`, `back`, `forward`, `click`, `type` (`--clear`, `--submit`), `press`, `scroll`, `wait`, plus `--tab` support on `errors` and `shot`.
  - Added [`skills/scope-browser/SKILL.md`](skills/scope-browser/SKILL.md) (covering Co-Dev self-verification, `⌥⇧I` UI pinning, and human-in-the-loop login/CAPTCHA handoff) and [`scripts/install.sh`](scripts/install.sh) to symlink `scope-ctx` into `~/.local/bin` and install the skill for local coding agents.
- **Verification**: expanded the Swift test suite to **50 suites / 538 tests**, plus real-app E2E verification of background Unicode/CJK/emoji typing, clicking, error inspection, screenshots, and live `409` takeover enforcement.

### Fixed
- **Background & unfocused tab input dispatch (`ScopeBrowserView.mm`)**: switched text insertion and key dispatch to CEF DevTools Protocol (`Input.insertText` / `Input.dispatchKeyEvent`) via `ExecuteDevToolsMethod`, fixing dropped keystrokes in hidden/unfocused Autopilot tabs and enabling reliable CJK + emoji input without stealing macOS window focus or triggering false Takeover events.

## [0.1.0] - 2026-12-06

### Added
- **Initial public release of Scope**: A native macOS browser built with **Swift + AppKit** on **CEF (Chromium 156)** around two core pillars — **Observability & Resource Discipline** and **Agent Co-View** — dual-licensed under `MIT OR Apache-2.0`.
- **Native macOS daily-driver shell (`Sources/Shell`, `Sources/Content`, `Sources/CEFKit`)**:
  - Clean SwiftPM module boundary (`ContentSurface` protocol) isolating the ObjC++ CEF 156 windowed engine (`SetAsChild` + `CefRunMessageLoop`, preserving native CJK IME) and four helper bundles.
  - Compact tab strip and permanent navigation toolbar (`←`, `→`, `↻`/`✕`, always-visible address bar, pin-mode and usage-panel toggles), command palette (`⌘K`), per-tab find bar (`⌘F`), floating downloads panel (`⌥⌘L`), popup-to-tab interception, right-click context menu, drag-and-drop & tab tear-off into new windows, macOS Services & Share menu, and full macOS keyboard shortcuts (`⌘L`, `⌘T`, `⌘N`, `⌘W`, `⌘⇧T`, `⌘⇧[`/`]`, `⌃Tab`, `⌥⌘←`/`→`, `⌘1–9`, `⌘.`).
  - **SQLite browsing history & Safari-style inline autocomplete**: Schema v3 WAL persistence with frecency ranking (`HistoryRanker`), floating dropdown suggestions (zero CEF resize), first-click full-URL selection, and inline highlighted suffix completion with Backspace non-rebound and CJK IME guards.
  - **Native Chrome DevTools (`⌥⌘I`)**: Full Chromium DevTools window via `CefBrowserHost::ShowDevTools`, accessible from the menu bar and right-click "Inspect Element".
- **Built-in Observability & Usage Panel (`⌘⇧E`)**:
  - 1Hz per-tab CPU and RSS attribution via renderer `browser_id ↔ pid` handshake and `KERN_PROCARGS2` helper role classification, with explicit `pending` / `ok` / `stale` / `hibernated` states (never displaying missing metrics as zero).
  - Lock-free IO-thread ring buffer (`ResourceLedger`) tracking bytes by resource type/origin, TTFB, and slowest requests per tab.
  - Non-overlapping 320pt right-side usage panel with 3-click drill-down (overview → tab origins → single origin) and deterministic Markdown/JSON report export (`⌘⇧S`, `scripts/report.sh`).
- **Background Tab Hibernation & Session Restore**:
  - SQLite WAL session persistence restoring only the active tab live while keeping inactive tabs as zero-cost `HibernatedSurface` placeholders, plus scroll position persistence across `⌘Q` and crash restarts.
  - Automatic background hibernation guarded by 7 fail-closed safety checks (playing media, dirty forms, active downloads, find bar, pending loads, POST pages, and custom non-modal JS dialogs).
  - Verified **0.07 MB per hibernated tab** (0.6 MB across 9 hibernated tabs) with **39–43 ms** local snapshot-overlay wake restoration (`CGWindowListCreateImage`, no screen-recording permission required).
- **Agent Co-View: Local Live Context Bridge & Native Pinning (`⌥⇧I`)**:
  - Authenticated loopback HTTP/1.1 bridge (`127.0.0.1:19222`, `Network.framework`, zero external dependencies) secured with a `0600` Bearer token (`~/.config/scope/bridge-token`) and strict `Host` / `Origin` DNS-rebinding protection.
  - Companion CLI (`scripts/scope-ctx`) exposing `tabs`, `active` (URL, title, scroll progress, highlighted selection, clean page text), `errors` (per-tab JS console warnings/errors + failed/4xx/5xx network requests), `screenshot` (true content-area PNG), `pins`, `pin-shot`, and `pin-done` / `pin-wontfix`.
  - Native Shadow DOM point/box UI pinning overlay (`⌥⇧I`) working on any webpage (with automatic `file:line:col` attribution when `data-src` is present via the included optional `tools/ui-pin-vite` Vite plugin), pixel-accurate cropped screenshots, JSONL storage compatible with per-project `.ui/pins.jsonl` mapping, and live bidirectional `done` status sync.
- **Build, Packaging & Verification**:
  - `./scripts/fetch-cef.sh` (SHA-1 verified CEF download; binaries kept out of git), `./scripts/build-app.sh` (ad-hoc signed `build/Scope.app`), and 490 Swift unit tests alongside automated regression, hibernation, and 30-minute soak harnesses.
