# Scope

A native macOS browser built with **Swift + AppKit** on **CEF (Chromium 156)**, designed around two core pillars:

1. **Observability & Resource Discipline**: real-time per-tab CPU / RSS / network attribution (`⌘⇧E`) and aggressive tab hibernation (`0.6 MB` for 9 hibernated tabs, ~39ms local restore).
2. **Agent Co-View**: making the browser a shared live context between human and AI coding/research agents — native `⌥⇧I` point/box UI pinning with true pixel screenshots, plus an authenticated local context bridge (`127.0.0.1:19222`) so external agents can inspect your active page, errors, and pins without manual copy-paste or screenshots.

## Features (v0.1)

- **Native macOS Shell**: compact tab strip + permanent navigation toolbar (`←`, `→`, `↻`/`✕`, omnibox, pin mode & observability toggles), downloads popover (`⌥⌘L`), find bar (`⌘F`), SQLite session restore.
- **Omnibox & History**: SQLite browsing history with frecency ranking, dropdown suggestions, and Safari-style inline URL autocomplete.
- **Native DevTools**: full Chromium DevTools window (`⌥⌘I` or right-click "Inspect Element").
- **Local Live Context Bridge**: loopback HTTP server (`127.0.0.1:19222`, Bearer token in `~/.config/scope/bridge-token`, `Host`/`Origin` validated) paired with `scripts/scope-ctx`.
- **Native Point / Box Pinning (`⌥⇧I`)**: Shadow DOM overlay that works on any page (with automatic `file:line:col` attribution when `data-src` is present), pixel-accurate cropped screenshots, and bidirectional `done` / `wontfix` status sync.

## Architecture

Enforced via SwiftPM targets in `Package.swift`:

- `Sources/Content` — engine-agnostic `ContentSurface` protocol
- `Sources/Browser` — pure Swift browser domain (`TabStore`, `SessionStore`, `ResourceLedger`, `Hibernation`, `History`, `PinStore`, `BridgeHTTP`)
- `Sources/CEFKit` & `Sources/CEFHelper` — ObjC++ isolation boundary around CEF 156
- `Sources/CEFContent` — `ContentSurface` implementation backed by `CEFKit`
- `Sources/Shell` — macOS AppKit shell (`BrowserWindowController`, `NavigationToolbarView`, `OmniboxView`, `AgentBridgeServer`, `PinCoordinator`, observability panel)
- `tools/ui-pin-vite` — Vite plugin (`stamp.js`) and reference React fixture for `data-src` source-line pinning

## Build & Run

```bash
# Run unit tests
swift test --disable-sandbox

# Build Scope.app (fetches CEF into vendor/cef if needed)
./scripts/build-app.sh

# Launch
open build/Scope.app
```

## Agent Context CLI (`scripts/scope-ctx`)

While `Scope.app` is running, any terminal or coding agent can query live browser state:

```bash
./scripts/scope-ctx tabs                         # list open/hibernated tabs
./scripts/scope-ctx active                       # active URL, selection, scroll, clean text
./scripts/scope-ctx errors                       # recent console warnings/errors & failed requests
./scripts/scope-ctx screenshot /tmp/page.png     # true content-area PNG
./scripts/scope-ctx pins                         # list open UI pins
./scripts/scope-ctx pin-shot p001 /tmp/p001.png  # fetch cropped pin screenshot
./scripts/scope-ctx pin-done p001 "Fixed"        # mark pin done (updates browser overlay live)
```

## Key Shortcuts

| Action | Shortcut |
|---|---|
| Focus address bar / Command palette | `⌘L` / `⌘K` |
| New tab / New window / Close tab / Reopen tab | `⌘T` / `⌘N` / `⌘W` / `⌘⇧T` |
| Previous / Next tab | `⌘⇧[` / `⌘⇧]` (or `⌃⇧Tab` / `⌃Tab`, `⌥⌘←` / `⌥⌘→`) |
| Back / Forward / Reload / Stop | `⌘[` / `⌘]` / `⌘R` / `⌘.` |
| Find in page / Next / Previous | `⌘F` / `⌘G` / `⌘⇧G` |
| Toggle Pin mode (Point / Box) | `⌥⇧I` |
| Open DevTools | `⌥⌘I` |
| Toggle Observability panel | `⌘⇧E` |
| Toggle Downloads | `⌥⌘L` |

## Docs

- [CHANGELOG.md](CHANGELOG.md) — release notes and notable changes
- [docs/SPEC.md](docs/SPEC.md) — original browser architecture & milestones M0–M3
- [docs/plans/M4-agent-coview.md](docs/plans/M4-agent-coview.md) — Agent Co-View & Daily-Driver roadmap
- [docs/plans/M4.md](docs/plans/M4.md) — paused Chromium self-build symbolization plan

## License

Dual-licensed under either [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option.

CEF (Chromium Embedded Framework) is fetched at build time by `scripts/fetch-cef.sh` and is licensed separately under its own BSD-3-Clause license.
