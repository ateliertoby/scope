# Changelog

All notable changes to `scope` are documented in this file.

## [0.4.0] - 2026-12-11

### Added
- **Agent-Native DevTools & Website Observability (`M7`)**:
  - Background `CefDevToolsMessageObserver` (`ScopeBrowserView.mm` / `CEFSurface.swift`) subscribing to CDP `Runtime.*` and bounded `Network.*` events per tab without opening a DevTools window or interfering with human `⌥⌘I` DevTools.
  - Pure Swift `DevToolsStore` with per-tab 100-entry ring buffers (preserving errors over noisy logs), automatic redaction of sensitive headers (`Authorization`, `Cookie`, `Set-Cookie`, `X-Api-Key`…), URL query secrets, and JSON/form body fields, plus 16 KB UTF-8 body truncation.
  - **Action delta errors**: `click`, `type`, `press`, `nav`, `reload`, `back`, and `forward` automatically report `newErrors` (printed as `⚠ new errors:` by `scope-ctx`) when an action triggers new JS errors or failed requests.
  - **Read-only DevTools Bridge & CLI (`scope-ctx`)**: `console [--level error|warn|all]`, `net [--failed] [--filter]`, `net-body <tab> <reqId>`, `inspect <@eN | CSS>` (box model, computed styles, 6-level parent layout chain, and center-point `coveredBy` occlusion hit-test), `audit` (Web Vitals DCL/load/FCP/LCP/CLS/Long Tasks, horizontal overflow offenders, broken images, a11y checks, Scope CPU/RSS/network, and error counts), and `storage` (`localStorage`/`sessionStorage` sizes + redacted previews and CDP `Network.getCookies` metadata without ever returning cookie values).
  - **Toolbar Error Pill**: subtle `⚠ N` badge in `NavigationToolbarView` (hidden when clean) that opens native DevTools on click.
- **Safe Self-Relaunch, Multi-Window Restore & Build Freshness**:
  - `scripts/build-app.sh` stamps `ScopeBuildID` (git SHA + UTC timestamp) into the built bundle's `Info.plist`; `GET /health` exposes `buildId`, `pid`, `userActive`, `idleSeconds`, and `appPath`.
  - `RelaunchGuard` and `POST /app/relaunch` refuse to interrupt active sessions (`409 Conflict` when Scope is frontmost, recently interacted with, showing a JS dialog, or downloading), and otherwise flush sessions and relaunch `Bundle.main.bundlePath` in the background.
  - `WindowSessionStore` (`windows.json` sibling of `session.db`) persists and restores the primary frame and all secondary windows (frames clamped to visible screens, tabs with scroll positions, inactive tabs hibernated).
  - Added `scope-ctx relaunch` (exit code `2` when busy) and automatic build freshness checks in `scope-ctx open` / `dock` (skips relaunch with a stderr note if user is busy; disable via `SCOPE_NO_AUTO_RELAUNCH=1`).
- **Verification**: expanded the Swift test suite to **60 suites / 661 tests** (0 new compiler warnings), plus live Chromium 156 E2E verification of DevTools capture, redaction, multi-window restore, and idle/busy self-relaunch.

### Fixed
- **Audit console warnings (`PageAuditScript`)**: separated `timeline()` (`performance.getEntriesByType` for `navigation`/`paint` only) from `observed()` (`PerformanceObserver` with `{type, buffered: true}` for `largest-contentful-paint`, `layout-shift`, and `longtask`), eliminating the 3 `"Deprecated API for given entry type."` warnings per `audit` run.
- **Initial page load network capture (`ScopeBrowserView.mm`, `CEFSurface.swift`)**: always initialize new browsers at `about:blank` and defer the first `LoadURL` until `Network.enable` (and any viewport `Emulation.*`) ACKs over CDP (with a 250ms run-loop timer fallback), clear the synthetic blank history entry via `Page.resetNavigationHistory`, and gate `StartupTrace.firstLoadEnd` on the real page load.
- **Hibernated snapshot pruning (`SnapshotStore`, `BrowserWindowController`)**: extracted `nonisolated static SnapshotStore.prune(directory:...)` and invoke it after background `writeEncoded` writes so orphaned snapshots from crashes respect `maxFiles` / `maxAge` / `maxTotalBytes`.
- **Secondary-window mouse wheel crash (`ScopeBrowserView.mm`)**: switched `sendMouseWheelAtX` to CDP `Input.dispatchMouseEvent` (`mouseWheel`), avoiding crashes in CEF's native `SendMouseWheelEvent` on `--new-window` windows.

### Changed
- **Codebase comment hygiene**: trimmed 5,620 lines of verbose essay comments and stale milestone tags across 154 files in `Sources/` and `scripts/` (21.9% → 9.3% comment density, zero code changes) while keeping non-obvious invariants concise and accurate.

## [0.3.0] - 2026-12-09

### Added
- **True Mobile Web Viewport & Fit-Window Sizing (`M6 M1`)**:
  - Per-tab `ViewportProfile` presets (`iPhone 16` `393×852 @3x`, `iPhone SE` `375×667 @2x`, `Pixel 9` `412×915`, `iPad` `768×1024`, custom `WxH`, and Portrait/Landscape rotation) wired through `ContentSurface` and CEF `ExecuteDevToolsMethod` (`Emulation.setDeviceMetricsOverride`, `setUserAgentOverride`, `setTouchEmulationEnabled`) with pre-creation queuing and hibernation wake re-application.
  - Fit-window resizing (`ViewportWindowSizing`): lowered `window.minSize.width` to `360pt`, added a compact `NavigationToolbarView` layout below `480pt`, and added a toolbar 📱 viewport toggle (`⌥⌘M`) with preset/rotation context menu that resizes the window to wrap mobile width without polluting desktop frame autosave and restores `savedDesktopFrame` on return to desktop.
- **Terminal Side-Window Docking & Cross-Window Bridge (`M6 M2`)**:
  - Pure `WindowDockPlanner` (Quartz-to-AppKit coordinate conversion, right/left/overlap placement with `8pt` gap and `visibleFrame` clamping) paired with `WindowDocking` (`CGWindowListCopyWindowInfo` anchor lookup requiring no Screen Recording or Accessibility permissions).
  - Exposed `POST /window/dock`, `POST /tabs/:id/viewport` (agent-controlled tabs only; `409` on `manual`), and optional `viewport` on `POST /tabs` (bridge version `m6-m2`), with cross-window tab lookup and app-wide 8-tab agent quota enforcement.
  - Extended `scripts/scope-ctx` with `dock`, `viewport`, and `open --side [--new-window] [--viewport V] [--landscape]`, plus automatic background cold-start (`open -g ... --args --background`) when Scope is not running.
- **FSD (Full Self-Driving) Mode with Accidental-Input Protection**:
  - Added `TabControl.fsd` alongside `manual` and `autopilot` (Co-Pilot) for agent-opened tabs (`--fsd` on `scope-ctx open`, `control: "fsd"` on `POST /tabs` and `POST /window/dock`).
  - Distinct purple tab/toolbar badge and lock-shield icon; accidental clicks, scrolls, and keystrokes in the page are swallowed without disturbing the test page or aborting the agent.
  - Deliberate takeover via `FSDTakeoverGate`: press `Esc` twice within `1.0s` (ignoring key repeats) or click the toolbar FSD button twice within `1.5s` (1st press arms orange confirmation).
  - Updated `scope-ctx --help`, `scope-ctx open --help`, and [`skills/scope-browser/SKILL.md`](skills/scope-browser/SKILL.md) with full Co-Pilot vs. FSD, docking, mobile viewport, and cold-start guidance.
- **Verification**: expanded the Swift test suite to **55 suites / 600 tests** (0 new compiler warnings), plus live E2E verification of cold-start side-window docking beside the host terminal and real mobile/iPad/desktop viewport switching.

### Fixed
- **Sandboxed shell anchor resolution (`WindowDocking`, `scope-ctx`)**: send `__CFBundleIdentifier` as `anchor_bundle_id` and fall back through `PID → bundle ID → NSWorkspace.frontmostApplication` so side-window docking locks onto the caller's actual terminal/IDE even when `ps` is blocked inside a sandbox.
- **Initial mobile navigation timing (`ScopeBrowserView.mm`)**: defer initial URL loading until `cefDidCreateBrowser` applies CDP emulation when a mobile viewport is active.
- **Cold-start lonely blank tab (`AgentBridgeServer`, `AgentContextProvider`)**: automatically close a window's lone pristine `about:blank` tab after opening a URL via `POST /window/dock`.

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
