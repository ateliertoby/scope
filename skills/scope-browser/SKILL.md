---
name: scope-browser
description: Use the local Scope macOS browser via `scope-ctx` to co-browse with the user, verify web apps end-to-end (open localhost in a background Co-Pilot or `--fsd` tab, snapshot interactive `@eN` refs, click/type/scroll, inspect console/network errors and screenshots), review/resolve `⌥⇧I` UI pins, or hand off login/CAPTCHA/JS-gated web pages to the user in a real browser.
---

# Scope Browser (`scope-ctx`)

Scope is a native macOS browser with a local authenticated HTTP bridge (`127.0.0.1:19222`, Bearer token at `~/.config/scope/bridge-token`). Use the `scope-ctx` CLI directly from shell — zero setup, no Playwright/Selenium required.

## 1. Check & Wake Scope

```bash
scope-ctx health
```

You rarely need this: `scope-ctx open` and `scope-ctx dock` auto-launch Scope in the background if it isn't running. Other commands don't. If `health` still fails after an `open`/`dock` (app not found, or `SCOPE_NO_AUTO_LAUNCH` is set), ask the user to open `Scope.app`.

## 2. Core Mental Model: Who Is Driving

- Every tab is in one of three control modes:

  | Mode | Driver | User input in the page | How the user takes over |
  |---|---|---|---|
  | `manual` | Human | Normal | (already driving) |
  | `autopilot`: **Co-Pilot**, default | Agent | Takes over immediately | Any click, scroll or keystroke in the page, or one `Esc` |
  | `fsd`: **FSD**, `open --fsd` | Agent | Swallowed; your run continues | `Esc` twice within 1s, or the toolbar button twice within 1.5s |

- **Use `--fsd` for automated E2E tests and multi-step verification**, so a user who is watching can't abort the run with a stray scroll or click. Use the default Co-Pilot for collaborative browsing, or whenever the user may want to step in.
- FSD only exists on tabs you open with `--fsd`; a user's own tab can only be handed over as `autopilot`.
- **Read commands** (`tabs`, `active`, `read <tab>`, `errors [tab]`, `snapshot <tab>`, `pins`, `pin-shot`) work on any tab.
- **Write commands** (`click`, `type`, `press`, `scroll`, `nav`, `reload`, `back`, `forward`, `wait`, `close`) ONLY work on **`autopilot`** or **`fsd`** tabs. On a `manual` tab, the bridge returns `HTTP 409: tab is in manual control`.
- `scope-ctx open <url>` opens a **background** `autopilot` tab by default so you never steal the user's focus.
- A `409` mid-run means the user took over, and in FSD that was deliberate: stop and ask, don't reopen the tab to carry on. When you finish operating a user's tab, always call `scope-ctx release <tab>` (works the same for `autopilot` and `fsd`).

## 3. Workflows

### A. Web App Self-Verification (Co-Dev)
1. Start the project's dev server (e.g. `http://localhost:5173`).
2. Open a background FSD tab (protected from accidental user input) and wait for load:
   ```bash
   TAB=$(scope-ctx open http://localhost:5173 --fsd | head -1)
   scope-ctx wait "$TAB" 1200
   ```
3. Inspect interactive elements, exercise flows, and verify zero runtime errors:
   ```bash
   scope-ctx snapshot "$TAB"                  # lists @e1, @e2...
   scope-ctx type "$TAB" @e1 "hello" --clear
   scope-ctx click "$TAB" @e2
   scope-ctx wait "$TAB" 500
   scope-ctx read "$TAB"                      # verify rendered text
   scope-ctx errors "$TAB"                    # verify 0 console/network errors
   ```
4. For visual inspection, open or bring the tab to foreground and capture a real pixel PNG:
   ```bash
   scope-ctx shot /tmp/scope-check.png --tab "$TAB"
   ```
5. Close your temporary agent tab when done: `scope-ctx close "$TAB"`.

#### Side-by-side & mobile
Dock Scope beside the terminal (keyboard focus stays in the terminal) and emulate a real mobile device:
```bash
TAB=$(scope-ctx open http://localhost:5173 --side --viewport mobile | head -1)
# add --new-window to leave the user's existing Scope window untouched
scope-ctx viewport "$TAB" ipad --landscape   # or iphone | iphone-se | pixel | 390x844 | desktop
scope-ctx dock --side left --width 480       # just move the window, no new tab
```
`viewport` needs an `autopilot` or `fsd` tab (`409` on `manual`); `dock --viewport` applies to the window's current tab.

### B. UI Pin Review (`⌥⇧I`)
When the user pins elements or regions on a page:
```bash
scope-ctx pins                               # list open pins with file:line or selector
scope-ctx pin-shot p001 /tmp/p001.png        # inspect cropped pixel screenshot
# ... make code fix ...
scope-ctx pin-done p001 "Fixed padding"      # turns pin green ✓ live in Scope
```

### C. Unblocking Login / 2FA / CAPTCHA / CLI-Blocked Sites
When `curl` or headless fetch hits login, 2FA, anti-bot/CAPTCHA, or heavy client-side rendering:
1. Open the URL in the **foreground** and immediately release control so the user can interact cleanly:
   ```bash
   TAB=$(scope-ctx open "https://example.com" --foreground | head -1)
   scope-ctx release "$TAB"
   ```
2. Ask the user to log in or complete the challenge in Scope (never attempt to bypass CAPTCHAs or access controls).
3. Once done, read the page with `scope-ctx read "$TAB"` (or ask the user to click the toolbar steering-wheel button to hand control back if further actions are needed).

## 4. Command Quick Reference

- **Inspect**: `health`, `tabs`, `active`, `read <tab>`, `errors [tab]`, `snapshot <tab>`, `shot [out.png] [--tab <tab>]`
- **Tabs**: `open [url] [--foreground] [--side] [--new-window] [--fsd] [--viewport V] [--landscape]`, `viewport <tab> V [--landscape] [--no-resize]`, `release <tab>`, `close <tab>`
- **Window**: `dock [--side auto|right|left] [--width N] [--viewport V] [--landscape] [--new-window] [--activate]`
- **Act** (`autopilot` / `fsd` tabs only): `nav <tab> <url>`, `reload <tab>`, `back <tab>`, `forward <tab>`, `click <tab> @eN`, `type <tab> @eN <text> [--clear] [--submit]`, `press <tab> <key>`, `scroll <tab> [--dx N] [--dy N] [--ref @eN]`, `wait <tab> <ms>`
- **Pins**: `pins [--all] [--url URL]`, `pin-done <id> [note]`, `pin-wontfix <id> [note]`, `pin-shot <id> [out.png]`
- Add `--json` to any command for raw JSON output.
