# Locket

Privacy-first macOS time-tracker. A menubar app that records where your time
goes — active app, window title, and (planned) browser tab + Slack channel +
keyboard activity — into a **local, encrypted SQLite store**, then visualizes
your day and week and (planned) writes a daily summary with insights.

Self-built alternative to Harvest / RescueTime / Rize. Everything stays on your
Mac; only aggregated stats (never raw keystrokes) ever leave, and only if you opt
into the optional LLM narrative.

- **Native** Swift + SwiftUI menubar app, single binary
- **Non-sandboxed** by necessity (window-title + keystroke access) → not Mac App Store
- **GRDB** SQLite storage, **CryptoKit** field-level encryption of all free text
- **Local-first** insights; optional Claude narrative on aggregates only

## What works today

- Active app + focus-duration tracking via `NSWorkspace` (**zero permissions**)
- Window titles via the Accessibility API (degrades to app-name-only if not granted)
- **Browser URLs** — active-tab URL + title for Brave / Chrome / Edge / Arc /
  Vivaldi / Opera / Safari (full URL encrypted, host in clear)
- **iTerm context** — working directory + git branch + GitHub PR number
- Encrypted-at-rest titles/URLs (AES-GCM, key in Keychain)
- **Dashboard**: Day timeline (Gantt) + Week stacked bars + per-app totals, with
  date navigation (prev/next, Today, calendar jump). "Time by app" rows **expand**
  into per-window-title and per-day breakdowns
- Live Accessibility permission status + Grant flow in the menubar

Planned (see `plan` / milestones in `CLAUDE.md`): idle/sleep handling, keystroke
metadata, browser/Slack context, privacy engine (denylist + redaction), daily
rollups, and the optional Claude summary.

## Build & run

No Xcode required — builds with the Swift toolchain (Command Line Tools).

```bash
./scripts/build-app.sh debug   # swift build → assemble .app → codesign (self-signed "Locket Dev")
open ~/.locket/build/Locket.app          # launch — menubar app, no Dock icon
```

Menubar dropdown: collection status, Accessibility permission + **Grant**,
**Open Dashboard**, Pause toggle, DB path, Quit (⌘Q).

To get window titles: menubar → **Grant** (opens System Settings → Accessibility),
enable Locket, then **relaunch** (AX grants only take effect on relaunch).

## Verify

CLT ships no XCTest/swift-testing, so checks run through the binary:

```bash
swift run Locket --selfcheck   # migrations + DB open; exits non-zero on failure
```

Dashboard headless (for screenshots/automation):

```bash
open -n ~/.locket/build/Locket.app --args --open-dashboard                  # Day view
open -n ~/.locket/build/Locket.app --args --open-dashboard --dashboard-week # Week view
```

## Your data

Plain SQLite at `~/Library/Application Support/Locket/locket.sqlite` — query it directly:

```bash
sqlite3 ~/Library/Application\ Support/Locket/locket.sqlite \
  "SELECT app_name, ROUND(SUM(COALESCE(ended_at,strftime('%s','now'))-started_at)/60.0,1)||'m'
   FROM app_focus WHERE day=date('now','localtime') GROUP BY app_name ORDER BY 2 DESC;"
```

Free-text columns (titles, URLs, raw text) are stored AES-GCM-encrypted in `*_enc`
BLOB columns; the 256-bit key lives in the login Keychain
(`com.sejas.locket.dbkey`). Numeric/aggregate columns stay cleartext for fast SQL.

Wipe everything and start fresh:

```bash
rm "$HOME/Library/Application Support/Locket/locket.sqlite"   # recreated on next launch
```

## Permissions

| Permission | Used for | Without it |
|---|---|---|
| Accessibility | window titles | blocks labeled by app only |
| Automation | browser URLs + iTerm context | window-title fallback |
| Input Monitoring | keystroke metadata *(planned)* | keyboard collector off |

Automation prompts the first time Locket scripts a browser/iTerm ("Locket wants
to control X") — click **Allow**. Until then those blocks fall back to titles.

A self-signed dev cert (`Locket Dev`) keeps TCC grants stable across rebuilds.
Screen Recording is deliberately **not** used.
