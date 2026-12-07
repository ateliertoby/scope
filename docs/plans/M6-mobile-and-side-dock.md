# M6: Mobile Web Viewport & Terminal Side-Window Docking

## Goal

Make Scope a true side-by-side companion for both **daily mobile web browsing** and **AI-assisted responsive web development**:

1. **True Mobile Web (CDP Emulation + Fit-Window Resize)**
   - Emulate mobile devices cleanly via CEF DevTools Protocol (`Emulation.setDeviceMetricsOverride`, `Emulation.setUserAgentOverride`, `Emulation.setTouchEmulationEnabled`) — not just narrowing the window.
   - Switching to a mobile viewport automatically resizes the Scope `NSWindow` to wrap the mobile width (e.g., `393pt` for iPhone 16) with zero wasted grey margin, and restores `savedDesktopFrame` when returning to Desktop.
   - Lower `window.minSize.width` from `640` to `360` and give `NavigationToolbarView` a clean compact layout below `480pt`.
   - Toolbar 📱 button (`⌥⌘M`) toggles Desktop ↔ Mobile (right-click / preset menu for `iPhone 16`, `iPhone SE`, `Pixel 9`, `iPad`, Portrait/Landscape).

2. **Terminal Side-Window Docking (`--side` / `dock`)**
   - `scope-ctx` walks its ancestor process tree to find the host GUI terminal/IDE PID (`anchor_pid`).
   - Scope queries `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)` (no Accessibility or Screen Recording permission required for `kCGWindowBounds` / `kCGWindowOwnerPID`) to locate the caller's window.
   - Pure geometry planner (`WindowDockPlanner`) places Scope neatly beside the terminal (prefer right edge with `8pt` gap, fallback left edge, fallback floating right overlay if terminal fills screen), matching top/height and clamping to `NSScreen.visibleFrame`.
   - Default moves/resizes the active Scope window; `--new-window` opens an independent `secondary` side window so existing desktop tabs stay untouched.

3. **First-Class Agent Control**
   - `POST /tabs/:id/viewport` (requires `autopilot` control, consistent with M5 security boundary; `409` on `manual` tabs).
   - `POST /window/dock` (dock current or new side window beside `anchor_pid`, optionally applying a viewport preset).
   - `POST /tabs` accepts optional `viewport` so an Agent can spawn a mobile Autopilot tab in one request.
   - `scope-ctx` adds `dock`, `viewport`, and `open --side --new-window --viewport ...`.

---

## Milestones

### M6 Milestone 1 — True Mobile Web Viewport & Fit-Window UI
- **Browser (`Sources/Browser/ViewportProfile.swift`)**:
  - `ViewportPreset`: `desktop`, `iphone` (`393×852 @3x`), `iphoneSE` (`375×667 @2x`), `pixel` (`412×915 @2.625x`), `ipad` (`768×1024 @2x`), plus custom `WxH` (`320...2560`).
  - `ViewportProfile`: `preset`, `width`, `height`, `deviceScaleFactor`, `isMobile`, `isLandscape`, `userAgent`, `touchEnabled`.
  - Pure parsing (`ViewportProfile.parse(_:landscape:)`), effective dimensions (`effectiveWidth` / `effectiveHeight`), and `TabModel.viewport: ViewportProfile = .desktop`.
- **Content (`Sources/Content/ContentSurface.swift`)**:
  - `ViewportEmulation` value type + `func setViewportEmulation(_ emulation: ViewportEmulation?)` (default no-op).
- **CEFKit & CEFContent (`ScopeBrowserView.h/.mm`, `CEFSurface.swift`)**:
  - `setViewportEmulationWidth:height:deviceScaleFactor:mobile:userAgent:touch:` & `clearViewportEmulation` via `host->ExecuteDevToolsMethod`.
  - Queue pending emulation if browser is not yet created, and apply immediately in `OnAfterCreated` so newly opened mobile tabs render in mobile mode from the start.
- **Shell (`BrowserWindowController.swift`, `NavigationToolbarView.swift`, `TabStripView.swift`)**:
  - `window.minSize = NSSize(width: 360, height: 420)`.
  - `NavigationToolbarView`: add 📱 viewport toggle button (active tint when mobile, right-click menu with presets + Rotate) and compact layout when `bounds.width < 480`.
  - Menu/shortcut `⌥⌘M` to toggle mobile viewport.
  - `BrowserWindowController`: apply viewport emulation to active tab; save `savedDesktopFrame` on Desktop→Mobile and restore on Mobile→Desktop; resize window to `width = max(effectiveWidth, 360)`, `height = min(effectiveHeight + chromeHeight, visibleFrame.height)` anchored cleanly inside `visibleFrame`.
- **Tests**: Unit tests for `ViewportProfile` parsing, presets, rotation, clamping, and `NavigationToolbarView` compact layout at `375pt`.

### M6 Milestone 2 — Terminal Side-Window Docking, Bridge Endpoints & CLI
- **Browser (`Sources/Browser/WindowDockPlanner.swift`)**:
  - Pure geometry planner converting Quartz top-left bounds → AppKit bottom-left bounds, and choosing right / left / floating-right docked `CGRect` with `8pt` gap, matched height, and `visibleFrame` clamping.
- **Shell (`Sources/Shell/WindowDocking.swift`, `WindowManager.swift`)**:
  - Resolve `anchor_pid` (or frontmost non-Scope GUI app if omitted) via `CGWindowListCopyWindowInfo`.
  - Support docking current window or spawning a `secondary` side window (`new_window: true`) with optional `activate: false` (default: bring visible without stealing terminal keyboard focus).
- **Bridge (`BridgeHTTP.swift`, `AgentBridgeServer.swift`, `AgentContextProvider.swift`)**:
  - `POST /tabs/:id/viewport` (Autopilot-only, `409` on manual).
  - `POST /window/dock` (dock current or new window beside `anchor_pid`, optional `viewport`, `width`, `side`, `new_window`, `activate`).
  - `POST /tabs` optional `viewport` field; `BridgeTabInfo` includes `viewport` summary.
  - Bump bridge version to `m6-m2`.
- **CLI & Skill (`scripts/scope-ctx`, `skills/scope-browser/SKILL.md`)**:
  - Auto-detect caller GUI app PID via ancestor process walk (`ps`).
  - Add `scope-ctx dock`, `scope-ctx viewport`, and `scope-ctx open --side --new-window --viewport ...`.
- **Tests & Real-App Verification**:
  - Unit tests for `WindowDockPlanner` (right fit, left fallback, full-screen overlay fallback, multi-monitor coordinates) and Bridge HTTP parsing/routing/409 enforcement.
  - Build `build/Scope.app` and run live E2E test (dock beside terminal, toggle mobile/desktop viewport, verify `window.innerWidth` & `navigator.userAgent`, verify `409` on manual tab).
