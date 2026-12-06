# Scope

A native macOS browser built with **Swift + AppKit** on **CEF (Chromium 156)**, designed around two core pillars:

1. **Observability & Resource Discipline**: real-time per-tab CPU / RSS / network attribution (`⌘⇧E`) and aggressive tab hibernation (`0.6 MB` for 9 hibernated tabs, ~39ms local restore).
2. **Agent Co-View & First-Class Browser Use**: making the browser a shared live workspace between human and AI coding/research agents — native `⌥⇧I` point/box UI pinning with true pixel screenshots, an authenticated local bridge (`127.0.0.1:19222`), and a Tesla-style **Autopilot Handover / Takeover** model so agents can open background tabs, snapshot interactive `@eN` refs, and drive real native inputs while the user can watch live or take back control instantly.

## Features

- **Native macOS Shell**: compact tab strip + permanent navigation toolbar (`←`, `→`, `↻`/`✕`, omnibox, pin mode, Autopilot handover/takeover toggle & observability panel), downloads popover (`⌥⌘L`), find bar (`⌘F`), SQLite session restore.
- **Omnibox & History**: SQLite browsing history with frecency ranking, dropdown suggestions, and Safari-style inline URL autocomplete.
- **Native DevTools**: full Chromium DevTools window (`⌥⌘I` or right-click "Inspect Element").
- **Autopilot Browser Use (Handover / Takeover)**:
  - Every tab has an explicit `manual` or `autopilot` control state. Agents open background `autopilot` tabs by default (accent badge + border in the tab strip, protected from hibernation) without stealing your focus.
  - Click the toolbar steering-wheel button to hand over your current tab to an agent; click, scroll, type, or press `Esc` at any moment for instant manual takeover (subsequent agent writes are rejected with `409 Conflict`).
  - Low-token interactive snapshots (`GET /tabs/:id/snapshot` → `@e1`, `@e2`… with password inputs redacted) and structured native actions (`navigate`, `click`, `type`, `press`, `scroll`, `wait`, `reload`, `back`, `forward`) dispatched through CEF/CDP with a subtle visual highlight ring — no arbitrary `eval` endpoint.
- **Local Live Context Bridge**: loopback HTTP server (`127.0.0.1:19222`, Bearer token in `~/.config/scope/bridge-token`, `Host`/`Origin` validated) supporting multi-tab inspection and paired with `scripts/scope-ctx` and the `scope-browser` agent skill.
- **Native Point / Box Pinning (`⌥⇧I`)**: Shadow DOM overlay that works on any page (with automatic `file:line:col` attribution when `data-src` is present), pixel-accurate cropped screenshots, and bidirectional `done` / `wontfix` status sync.

## Architecture

Enforced via SwiftPM targets in `Package.swift`:

- `Sources/Content` — engine-agnostic `ContentSurface` protocol
- `Sources/Browser` — pure Swift browser domain (`TabStore`, `SessionStore`, `ResourceLedger`, `Hibernation`, `History`, `PinStore`, `BridgeHTTP`, `PageSnapshotScript`)
- `Sources/CEFKit` & `Sources/CEFHelper` — ObjC++ isolation boundary around CEF 156
- `Sources/CEFContent` — `ContentSurface` implementation backed by `CEFKit`
- `Sources/Shell` — macOS AppKit shell (`BrowserWindowController`, `NavigationToolbarView`, `OmniboxView`, `AgentBridgeServer`, `AutopilotTakeover`, `PinCoordinator`, observability panel)
- `skills/scope-browser` — agent skill teaching coding agents Co-Dev verification, UI pinning, and human-in-the-loop login/CAPTCHA handoff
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

While `Scope.app` is running, any terminal or coding agent can inspect or drive tabs via `scope-ctx` (or `./scripts/scope-ctx` without installing):

```bash
# Co-Browse & Inspection (any tab)
scope-ctx tabs                                   # list tabs with [autopilot] / [agent] tags
scope-ctx active                                 # active URL, selection, scroll, clean text
scope-ctx read <tab>                             # inspect a specific tab without stealing focus
scope-ctx errors [tab]                           # recent console warnings/errors & failed requests
scope-ctx shot /tmp/page.png [--tab <tab>]       # true content-area PNG

# Autopilot Browser Use (autopilot tabs only)
TAB=$(scope-ctx open http://localhost:5173 | head -1)
scope-ctx snapshot "$TAB"                        # list visible interactive elements (@e1, @e2...)
scope-ctx type "$TAB" @e1 "hello" --clear        # native input (works in background tabs, CJK/emoji safe)
scope-ctx click "$TAB" @e2                       # scroll into view, flash ring, click
scope-ctx release "$TAB"                         # hand control back to the user
scope-ctx close "$TAB"                           # close an agent-owned autopilot tab

# UI Pinning (⌥⇧I)
scope-ctx pins                                   # list open UI pins
scope-ctx pin-shot p001 /tmp/p001.png            # fetch cropped pin screenshot
scope-ctx pin-done p001 "Fixed"                  # mark pin done (updates browser overlay live)
```

## Key Shortcuts

| Action | Shortcut |
|---|---|
| Focus address bar / Command palette | `⌘L` / `⌘K` |
| New tab / New window / Close tab / Reopen tab | `⌘T` / `⌘N` / `⌘W` / `⌘⇧T` |
| Previous / Next tab | `⌘⇧[` / `⌘⇧]` (or `⌃⇧Tab` / `⌃Tab`, `⌥⌘←` / `⌥⌘→`) |
| Back / Forward / Reload / Stop | `⌘[` / `⌘]` / `⌘R` / `⌘.` |
| Find in page / Next / Previous | `⌘F` / `⌘G` / `⌘⇧G` |
| Instant Autopilot Takeover (emergency stop) | `Esc` (or click / scroll / type in page) |
| Toggle Pin mode (Point / Box) | `⌥⇧I` |
| Open DevTools | `⌥⌘I` |
| Toggle Observability panel | `⌘⇧E` |
| Toggle Downloads | `⌥⌘L` |

## Docs

- [CHANGELOG.md](CHANGELOG.md) — release notes and notable changes
- [docs/plans/M5-browser-use.md](docs/plans/M5-browser-use.md) — First-Class Browser Use & Autopilot design
- [skills/scope-browser/SKILL.md](skills/scope-browser/SKILL.md) — Agent Co-Browse / Co-Dev / Handover workflow skill
- [docs/plans/M4-agent-coview.md](docs/plans/M4-agent-coview.md) — Agent Co-View & Daily-Driver roadmap
- [docs/SPEC.md](docs/SPEC.md) — original browser architecture & milestones M0–M3
- [docs/plans/M4.md](docs/plans/M4.md) — paused Chromium self-build symbolization plan

## License

Dual-licensed under either [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option.

CEF (Chromium Embedded Framework) is fetched at build time by `scripts/fetch-cef.sh` and is licensed separately under its own BSD-3-Clause license.
