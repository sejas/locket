# CLAUDE.md — Locket

Orientation for Claude Code sessions on this repo. Read this first.

## What this is

Privacy-first macOS menubar time-tracker (Harvest/RescueTime alt). Tracks active
app + window title + (planned) browser/Slack/keyboard into a local **encrypted
SQLite** store; visualizes day/week; (planned) writes a daily LLM summary.
Single user, runs on the owner's own Mac, self-monitoring. See `README.md` for
product/usage. The full design + milestone plan lives at
`~/.claude/plans/i-want-to-build-resilient-locket.md`.

## Hard environment constraints (do not fight these)

- **No full Xcode** — only Command Line Tools. `xcodebuild` is unavailable.
  Build with **SwiftPM** only. Swift 6.3, strict concurrency ON.
- **No XCTest / swift-testing** (they ship with Xcode). Tests run via the app
  binary's `--selfcheck` mode (`Sources/Locket/SelfCheck.swift`), NOT a test target.
- **No real signing identity** — a self-signed cert `Locket Dev` is in the login
  Keychain. `scripts/build-app.sh` signs with it. Stable cert ⇒ TCC grants persist
  across rebuilds. Do not change bundle id (`com.sejas.locket`) or the identity.
- **App must be non-sandboxed** (CGEventTap + cross-app AX need it). ⇒ no App Store.
- **Repo is under iCloud Desktop&Documents sync** — the fileprovider daemon
  re-adds `com.apple.FinderInfo` xattrs and races `codesign`. Fix: the build
  outputs to `~/.locket/build` (home root, outside that sync), so signing is
  clean. Don't move the build back into the repo tree.

## Build / run / verify

```bash
./scripts/build-app.sh debug                # build + assemble + sign → ~/.locket/build/Locket.app
open ~/.locket/build/Locket.app                        # run (menubar, no Dock icon)
swift run Locket --selfcheck                 # verification gate (exits non-zero on fail)
swift build -c debug                         # compile only

# Dashboard headless (screenshots/automation):
open -n ~/.locket/build/Locket.app --args --open-dashboard [--dashboard-week]
```

Inspect data: `sqlite3 ~/Library/Application\ Support/Locket/locket.sqlite`.
Kill running instances: `pkill -f "Locket.app/Contents/MacOS/Locket"`.

## Architecture (data flows one direction: collectors → store → UI)

```
NSWorkspace focus + AX title  →  ActivityTracker  →  ActivityStore (async GRDB)
                                        │                    │
                                  PermissionManager     SQLite (encrypted *_enc)
                                                             │
                                   DashboardModel  ←  reads  ┘
                                        │
                                   DashboardView (Swift Charts)
```

## Source map

| Path | Role |
|---|---|
| `App/LocketApp.swift` | `@main` entry; intercepts `--selfcheck`; MenuBarExtra + Dashboard `Window` scene |
| `App/AppDelegate.swift` | `--open-dashboard` test harness only (floating NSWindow). Not the production path |
| `App/AppModel.swift` | `@Observable @MainActor` root state; owns PermissionManager + ActivityTracker; starts collection |
| `Permissions/PermissionManager.swift` | Accessibility status/request/deep-link; 2s poll, stops once granted |
| `Collectors/ActivityTracker.swift` | **Core collector.** NSWorkspace activation + 3s poll → resolves context, rotates `app_focus` on (app, resolved-title) change; writes `context_events` for browsers. Accuracy invariants: interval never spans sleep/lock/quit/pause/idle or a day boundary; open row heartbeats `last_seen_at` every 10th tick (30s); idle (≥180s no input, via `CGEventSource`, no permission) closes retroactively at last-input and opens an `is_idle` row. Latest-wins serialization with pause/suspend re-checks after every await. Unchanged browser/iTerm probes re-resolve every 3rd tick (9s), probe changes immediately |
| `Collectors/ContextResolver.swift` | Off-main `actor`: browser active-tab URL+title (compiled-once AppleScript), iTerm cwd + git branch (**in-process `.git/HEAD` read — NEVER a `git` subprocess**, see Gotchas) + gh PR (subprocess, 15-min cache). Best-effort, degrades to AX title. Needs **Automation** permission |
| `Privacy/Crypto.swift` | CryptoKit AES-GCM seal/open + salted hash; key in Keychain |
| `Storage/Database.swift` | GRDB `DatabasePool`, app-support path, runs migrator |
| `Storage/Migrations.swift` | `v1_schema` — all 8 tables. **Referenced tables created first** (no forward FKs) |
| `Storage/Models.swift` | `AppFocus` GRDB record (snake_case CodingKeys); `.title` decrypts |
| `Storage/ActivityStore.swift` | Async read/write: open/close intervals, day intervals, week totals |
| `UI/DashboardModel.swift` | `@Observable` Day/Week state, date nav, derived totals |
| `UI/DashboardView.swift` | Swift Charts: Day Gantt (`BarMark xStart/xEnd`), Week stacked bars + totals |
| `UI/MenuPopoverView.swift` | Menubar dropdown; today + this-week active totals (one week query per open) |
| `Support/{DateUtils,Format}.swift` | local-day strings, Monday-week, duration/time formatting, per-app color |

## Schema (SQLite, snake_case)

`app_focus` is the spine (one row per (app, title) span; `ended_at NULL` = ongoing,
counted to `now` at query time; `last_seen_at` heartbeat bumps every 30s so the
launch-time dangling sweep closes crashed rows at `COALESCE(last_seen_at, started_at)` —
never at the new launch time). Others: `context_events` (browser/slack, planned),
`keystroke_buckets` (planned), `captured_text` (opt-in, planned), `projects`,
`tag_rules`, `app_policies` (per-app capture/denylist), `daily_summaries` (rollups +
encrypted narrative). Free text → `*_enc` BLOB via `Crypto`; numbers stay cleartext.
`day` column = `'YYYY-MM-DD'` local, used for fast day/range filters.

## Conventions

- Swift 6 strict concurrency: UI/state types are `@MainActor`; cross-actor data
  types are `Sendable` (`Database`, `ActivityStore`, `DayAppTotal`). DB writes are
  `async` off-main via GRDB. If a global like `kAXTrustedCheckOptionPrompt` trips
  concurrency, use its string-literal value instead.
- Collectors NEVER write raw text by default — only metadata. Anything sensitive
  goes through `Crypto` and (later) the privacy engine first.
- Permissions must **degrade**, never crash: no Accessibility ⇒ titles `nil`
  (a normal, frequent state), app still tracks app-level.
- New schema = new `m.registerMigration` block; never edit `v1_schema` in place.
- Add a `--selfcheck` case for anything testable (it's the only test gate).

## Gotchas

- AX grant needs an **app relaunch** to take effect.
- Window titles are `nil` until Accessibility is granted — expected.
- **Browser URLs / iTerm context need Automation.** First AppleScript to a target
  shows "Locket wants to control X". Until allowed, ContextResolver returns nil and
  falls back to AX title. Not yet surfaced in the menubar UI (no Automation status dot).
- iTerm `session.path` needs Shell Integration; gh PR needs `gh` installed + authed.
- **Never spawn a subprocess whose first filesystem touch is inside a TCC-protected
  folder** (~/Documents, ~/Desktop, ~/Downloads). The consent dialog blocks the
  *accessing* process; our kill-timeout terminated it before the user could answer,
  so TCC never persisted the choice and re-prompted every poll (the old `git -C`
  branch lookup). Do the first touch in-process (e.g. read `.git/HEAD`) — Locket
  stays alive through the dialog, the answer sticks, prompt shows once. `gh` runs
  only after that read succeeds, so it inherits the settled grant.
- The `--open-dashboard` flag uses an AppKit `NSHostingView` window (test only).
  The real path is the menubar "Open Dashboard" button → SwiftUI `Window` scene.
- Global no-commit rule applies UNLESS the user explicitly asks. Public remote
  exists: `github.com/sejas/locket` — commit/push only on explicit request.
  Don't post reviews online. A PreToolUse hook caps commit messages at 75 chars
  total, so commits are subject-only; split work into atomic commits instead.

## Status & next

Done: M0 skeleton, M1 app tracking, M2 (Accessibility only), M3 window titles,
the Dashboard (Day/Week + expandable per-app detail), **M6 browser/terminal
context** (Brave/Chrome/Edge/Arc/Vivaldi/Opera/Safari URLs + iTerm path/branch/PR
→ `context_events`), and **M4 accuracy round**: sleep/lock/quit/pause/idle interval
closing, heartbeat + accurate dangling close, midnight rotation, launch/pause race
fixes, Keychain-safe crypto key handling, deadlock-free subprocess runner, dashboard
auto-refresh (10s), in-process `.git/HEAD` branch read (ended the Documents TCC
prompt loop), hour-clamped day-chart domain, cancellation-safe dashboard loads
(a dying `.task` must never wipe state a newer one loaded), view-only
`--open-dashboard` harness instances, active-hours totals (menubar popover +
week header). Next per plan: M5 keystroke metadata (CGEventTap + secure-field
gate), Slack channel context, an **Automation permission flow in the UI**, M7 privacy
engine (denylist + redaction), M8 rollups, M10 Claude narrative (`claude-opus-4-8`,
aggregates only), M11 auto-start + packaging.
