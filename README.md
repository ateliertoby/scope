# Scope

A native macOS browser built with **Swift + AppKit** on **CEF (Chromium 156)**, designed around two core pillars:

1. **Observability & Resource Discipline**: real-time per-tab CPU / RSS / network attribution (`⌘⇧E`) and aggressive tab hibernation (`0.6 MB` for 9 hibernated tabs, ~39ms local restore).
2. **Agent Co-View (M4)**: making the browser a shared live context between human and AI coding/research agents — native `⌥⇧I` point/box UI pinning with true pixel screenshots, plus a local authenticated context bridge (`127.0.0.1`) so external agents can see what you're looking at without manual copy-paste or screenshots.

## Architecture

Enforced via SwiftPM targets in `Package.swift`:

- `Sources/Content` — engine-agnostic `ContentSurface` protocol
- `Sources/Browser` — pure Swift browser domain (`TabStore`, `SessionStore`, `ResourceLedger`, `Hibernation`, `History`)
- `Sources/CEFKit` & `Sources/CEFHelper` — ObjC++ isolation boundary around CEF 156
- `Sources/CEFContent` — `ContentSurface` implementation backed by `CEFKit`
- `Sources/Shell` — macOS AppKit shell (`BrowserWindowController`, omnibox, tab strip, observability panel)
- `tools/ui-pin-vite` — Vite plugin (`stamp.js`) and reference React fixture for `data-src` source-line pinning

## Build & Test

```bash
# Run unit tests
swift test --disable-sandbox

# Build app bundle (requires CEF fetched in vendor/cef via scripts/fetch-cef.sh)
./scripts/build-app.sh
```

## Docs

- [docs/SPEC.md](docs/SPEC.md) — original browser architecture & milestones M0–M3
- [docs/plans/M4-agent-coview.md](docs/plans/M4-agent-coview.md) — active roadmap (Daily-driver baseline + Local Live Context Bridge + Native Pin Mode)
- [docs/plans/M4.md](docs/plans/M4.md) — paused Chromium self-build symbolization plan
