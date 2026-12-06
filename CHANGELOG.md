# Changelog

All notable changes to `scope` are documented in this file.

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
