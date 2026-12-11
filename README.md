# Scope

A native macOS browser built with **Swift + AppKit** on **CEF (Chromium 156)**, designed around three core pillars:

1. **Observability & Resource Discipline**: real-time per-tab CPU / RSS / network attribution (`⌘⇧E`) and aggressive tab hibernation (`0.6 MB` for 9 hibernated tabs, ~39ms local restore).
2. **Agent Co-View & First-Class Browser Use**: making the browser a shared live workspace between human and AI coding/research agents — native `⌥⇧I` point/box UI pinning with true pixel screenshots, an authenticated local bridge (`127.0.0.1:19222`), a Tesla-style **Co-Pilot (`autopilot`) / Full Self-Driving (`fsd`)** control model, true mobile viewport emulation with fit-window sizing, and automatic terminal side-window docking.
3. **Agent-Native DevTools & Website Observability**: agents get Chrome-DevTools-grade diagnostics over the bridge (console stack traces, network requests and bodies, element layout inspection, Web Vitals and site-health audits, storage/cookie summaries), all redacted and read-only, so nobody has to open DevTools and copy-paste.

## Features

- **Native macOS Shell**: compact tab strip + permanent navigation toolbar (`←`, `→`, `↻`/`✕`, omnibox, mobile viewport toggle, pin mode, Autopilot/FSD handover/takeover toggle & observability panel; compacts cleanly down to `360pt` width), downloads popover (`⌥⌘L`), find bar (`⌘F`), SQLite session restore.
- **Omnibox & History**: SQLite browsing history with frecency ranking, dropdown suggestions, and Safari-style inline URL autocomplete.
- **Native DevTools**: full Chromium DevTools window (`⌥⌘I` or right-click "Inspect Element"), plus a low-key toolbar `⚠ N` error pill (hidden when the tab is clean) that opens DevTools on click.
- **Agent-Native DevTools & Website Observability (M7)**: a background `CefDevToolsMessageObserver` captures CDP `Runtime.*` / `Network.*` events per tab without opening a DevTools window. Everything below is read-only and works on any tab:
  - **Console & Network**: `console` (full stack traces, unhandled rejections), `net` (request list, `--failed`, `--filter`), and `net-body` (request/response bodies via `Network.getResponseBody`, 16 KB cap). Sensitive headers (`Authorization`, `Cookie`, `Set-Cookie`, `X-Api-Key`…), URL query keys (`token`, `secret`, `session`, `sig`…) and JSON/form body fields are redacted automatically.
  - **Action delta errors**: every `click` / `type` / `press` / `nav` / `reload` result carries `newErrors` (printed as `⚠ new errors:`) when the action triggered new JS errors or failed requests.
  - **Element inspect** (`inspect @eN | selector`): bounding rect, box model, key computed styles, a 6-level parent chain with layout hints (`flex`, `grid`, `overflow:hidden`, `fixed`…), visibility and in-viewport flags, and a center-point hit test (`coveredBy`) that names the overlay stealing a button's clicks.
  - **Site audit** (`audit`): DCL / load / FCP / LCP / CLS / long tasks, DOM size, horizontal overflow plus the outermost offending elements, broken images, images without `alt`, unlabeled buttons, Scope's own per-tab CPU / RSS / network, and error counts.
  - **Storage summary** (`storage`): `localStorage` / `sessionStorage` keys and UTF-8 sizes (sensitive keys have no preview) and cookie metadata from CDP `Network.getCookies` (`HttpOnly`, `Secure`, `SameSite`, expiry). Cookie values are never returned.
- **Three-Tier Driving Model (Manual / Co-Pilot / FSD)**:
  - **`manual`**: human control; agents are read-only (`409 Conflict` on any write).
  - **`autopilot` (Co-Pilot, default)**: agents open background tabs (blue badge + border, protected from hibernation) or take a handed-over user tab via the toolbar steering-wheel button. Any human click, scroll, keystroke in the page, or single `Esc` immediately takes back control.
  - **`fsd` (`open --fsd`, Full Self-Driving)**: agent-opened tabs only (purple badge + border + lock-shield icon) designed for automated E2E runs. Accidental clicks, scrolls, and keystrokes in the page are swallowed so watching a test never aborts it; deliberate human takeover requires pressing `Esc` twice within `1.0s` (ignoring key repeats) or clicking the toolbar FSD button twice within `1.5s` (1st press arms orange confirmation).
  - Low-token interactive snapshots (`GET /tabs/:id/snapshot` → `@e1`, `@e2`… with password inputs redacted) and structured native actions (`navigate`, `click`, `type`, `press`, `scroll`, `wait`, `reload`, `back`, `forward`) dispatched through CEF/CDP with a subtle visual highlight ring — no arbitrary `eval` endpoint.
- **True Mobile Web Viewport & Fit-Window Sizing (`⌥⌘M`)**:
  - Real CEF/CDP device emulation (`Emulation.setDeviceMetricsOverride`, `setUserAgentOverride`, `setTouchEmulationEnabled`) for `iPhone 16` (`393×852 @3x`), `iPhone SE` (`375×667 @2x`), `Pixel 9` (`412×915`), `iPad` (`768×1024`), custom `WxH`, and Portrait/Landscape rotation.
  - Switching to a mobile viewport automatically resizes the window to wrap the device width (down to `360pt`, zero wasted grey canvas) without polluting desktop frame autosave, and restores the saved desktop frame when switching back.
- **Terminal Side-Window Docking, Auto Cold-Start & Safe Self-Relaunch**:
  - `scope-ctx open <url> --side` (or `scope-ctx dock`) locates the caller's terminal or IDE window via PID / `__CFBundleIdentifier` / `NSWorkspace` using `CGWindowListCopyWindowInfo` (no Screen Recording or Accessibility permissions required) and docks Scope neatly beside it without stealing keyboard focus (add `--new-window` for a separate secondary side window).
  - If `Scope.app` is not running, `scope-ctx open` and `scope-ctx dock` automatically cold-start it in the background (`open -g ... --args --background`) and replace any lonely initial blank tab.
  - **Safe Self-Relaunch & Multi-Window Restore**: `scripts/build-app.sh` stamps `ScopeBuildID` into the built bundle; `scope-ctx relaunch` (and automatic freshness checks in `open` / `dock`) gracefully relaunch Scope into a newer build and reopen all primary + secondary windows at their saved frames, tabs, and scroll positions (`windows.json`). If Scope is active, recently interacted with, showing a JS dialog, or downloading, `POST /app/relaunch` refuses with `409 Conflict` so active browsing is never interrupted.
- **Local Live Context Bridge**: loopback HTTP server (`127.0.0.1:19222`, Bearer token in `~/.config/scope/bridge-token`, `Host`/`Origin` validated) supporting cross-window tab lookup and paired with `scripts/scope-ctx` and the `scope-browser` agent skill.
- **Native Point / Box Pinning (`⌥⇧I`)**: Shadow DOM overlay that works on any page (with automatic `file:line:col` attribution when `data-src` is present), pixel-accurate cropped screenshots, and bidirectional `done` / `wontfix` status sync.

## Architecture

Enforced via SwiftPM targets in `Package.swift`:

- `Sources/Content` — engine-agnostic `ContentSurface` protocol & `ViewportEmulation`
- `Sources/Browser` — pure Swift browser domain (`TabStore`, `SessionStore`, `WindowSessionStore`, `RelaunchGuard`, `ResourceLedger`, `Hibernation`, `History`, `PinStore`, `BridgeHTTP`, `PageSnapshotScript`, `ViewportProfile`, `WindowDockPlanner`), plus the M7 DevTools layer: `DevToolsStore` (CDP parsing, redaction, per-tab ring buffers) and the read-only page scripts `PageInspectScript` / `PageAuditScript` / `PageStorageScript` (JS builders + untrusted-JSON parsers, unit-tested without CEF)
- `Sources/CEFKit` & `Sources/CEFHelper` — ObjC++ isolation boundary around CEF 156
- `Sources/CEFContent` — `ContentSurface` implementation backed by `CEFKit`
- `Sources/Shell` — macOS AppKit shell (`BrowserWindowController`, `NavigationToolbarView`, `OmniboxView`, `AgentBridgeServer`, `AgentContextProvider` (+`Act`, +`DevTools`), `AutopilotTakeover`, `FSDTakeoverGate`, `WindowDocking`, `PinCoordinator`, observability panel)
- `skills/scope-browser` — agent skill teaching coding agents Co-Dev verification, the DevTools debugging loop, UI pinning, and human-in-the-loop login/CAPTCHA handoff
- `tools/ui-pin-vite` — Vite plugin (`stamp.js`) and reference React fixture for `data-src` source-line pinning

## Build & Run

```bash
# Run unit tests
swift test --disable-sandbox

# Build Scope.app (fetches CEF into vendor/cef if needed)
./scripts/build-app.sh

# Launch
open build/Scope.app

# Optional: install `scope-ctx` into ~/.local/bin and the `scope-browser` skill
./scripts/install.sh
```

## Agent CLI (`scope-ctx`)

Any terminal or coding agent can inspect or drive tabs via `scope-ctx` (or `./scripts/scope-ctx` without installing). `open` and `dock` auto-launch `Scope.app` in the background if it is not already running:

```bash
# Co-Browse & Inspection (any tab)
scope-ctx tabs                                   # list tabs with [autopilot] / [fsd] / [mobile] tags
scope-ctx active                                 # active URL, selection, scroll, clean text
scope-ctx read <tab>                             # inspect a specific tab without stealing focus
scope-ctx errors [tab]                           # recent console warnings/errors & failed requests
scope-ctx shot /tmp/page.png [--tab <tab>]       # true content-area PNG

# Browser Use: Co-Pilot (default) & FSD (--fsd for E2E runs)
TAB=$(scope-ctx open http://localhost:5173 --fsd | head -1)
scope-ctx snapshot "$TAB"                        # list visible interactive elements (@e1, @e2...)
scope-ctx type "$TAB" @e1 "hello" --clear        # native input (works in background tabs, CJK/emoji safe)
scope-ctx click "$TAB" @e2                       # scroll into view, flash ring, click
scope-ctx release "$TAB"                         # hand control back to the user
scope-ctx close "$TAB"                           # close an agent-owned tab

# Side-Window Docking & Mobile Viewport
TAB=$(scope-ctx open http://localhost:5173 --side --viewport mobile | head -1)
scope-ctx viewport "$TAB" ipad --landscape       # iphone | iphone-se | pixel | ipad | 390x844 | desktop
scope-ctx dock --side left --new-window          # dock a separate side window beside your terminal

# Agent-Native DevTools (read-only, any tab; [tab] defaults to the active tab)
scope-ctx console [tab] --level error            # JS errors + unhandled rejections with stack traces
scope-ctx net [tab] --failed                     # failed requests (r1, r2…); --filter /api/ to narrow
scope-ctx net-body <tab> r3                      # redacted headers + request/response body (16KB max)
scope-ctx inspect [tab] @e3                      # box model, styles, parents, visibility, coveredBy
scope-ctx inspect [tab] ".checkout > button"     # same, by CSS selector
scope-ctx audit [tab]                            # Web Vitals, overflow offenders, broken images, a11y, CPU/RSS, errors
scope-ctx storage [tab]                          # localStorage/sessionStorage keys & sizes, cookie flags (never values)

# UI Pinning (⌥⇧I) & Build Freshness
scope-ctx pins                                   # list open UI pins
scope-ctx pin-shot p001 /tmp/p001.png            # fetch cropped pin screenshot
scope-ctx pin-done p001 "Fixed"                  # mark pin done (updates browser overlay live)
scope-ctx health                                 # bridge status, running vs disk buildId, user idle state
scope-ctx relaunch                               # restart into newest build & reopen all windows (exits 2 if busy)
```

## Key Shortcuts

| Action | Shortcut |
|---|---|
| Focus address bar / Command palette | `⌘L` / `⌘K` |
| New tab / New window / Close tab / Reopen tab | `⌘T` / `⌘N` / `⌘W` / `⌘⇧T` |
| Previous / Next tab | `⌘⇧[` / `⌘⇧]` (or `⌃⇧Tab` / `⌃Tab`, `⌥⌘←` / `⌥⌘→`) |
| Back / Forward / Reload / Stop | `⌘[` / `⌘]` / `⌘R` / `⌘.` |
| Find in page / Next / Previous | `⌘F` / `⌘G` / `⌘⇧G` |
| Toggle Mobile Viewport (right-click 📱 for presets) | `⌥⌘M` |
| Co-Pilot Takeover (instant stop) | `Esc` (or click / scroll / type in page) |
| FSD Takeover (deliberate stop) | `Esc` ×2 within `1s` (or toolbar FSD button ×2 within `1.5s`) |
| Toggle Pin mode (Point / Box) | `⌥⇧I` |
| Open DevTools | `⌥⌘I` |
| Toggle Observability panel | `⌘⇧E` |
| Toggle Downloads | `⌥⌘L` |

## Docs

- [CHANGELOG.md](CHANGELOG.md) — release notes and notable changes
- [docs/plans/M7-agent-devtools.md](docs/plans/M7-agent-devtools.md) — Agent-Native DevTools & Website Observability design
- [docs/plans/M6-mobile-and-side-dock.md](docs/plans/M6-mobile-and-side-dock.md) — Mobile Web Viewport & Terminal Side-Window Docking design
- [docs/plans/M5-browser-use.md](docs/plans/M5-browser-use.md) — First-Class Browser Use & Autopilot design
- [skills/scope-browser/SKILL.md](skills/scope-browser/SKILL.md) — Agent Co-Browse / Co-Dev / Handover workflow skill
- [docs/plans/M4-agent-coview.md](docs/plans/M4-agent-coview.md) — Agent Co-View & Daily-Driver roadmap
- [docs/SPEC.md](docs/SPEC.md) — original browser architecture & milestones M0–M3
- [docs/plans/M4.md](docs/plans/M4.md) — paused Chromium self-build symbolization plan

## License

Dual-licensed under either [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option.

CEF (Chromium Embedded Framework) is fetched at build time by `scripts/fetch-cef.sh` and is licensed separately under its own BSD-3-Clause license.
