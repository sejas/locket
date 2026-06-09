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
  re-adds `com.apple.FinderInfo` xattrs and races `codesign`. The build script
  retries sign 5× with `xattr -cr`; that's expected, not a bug.

## Build / run / verify

```bash
./scripts/build-app.sh debug                # build + assemble + sign → build/Locket.app
open build/Locket.app                        # run (menubar, no Dock icon)
swift run Locket --selfcheck                 # verification gate (exits non-zero on fail)
swift build -c debug                         # compile only

# Dashboard headless (screenshots/automation):
open -n build/Locket.app --args --open-dashboard [--dashboard-week]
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
| `Permissions/PermissionManager.swift` | Accessibility status/request/deep-link; 2s poll |
| `Collectors/ActivityTracker.swift` | **Core collector.** NSWorkspace activation + 3s poll → rotates `app_focus` intervals on (app, title) change. AX title read. Latest-wins write serialization |
| `Privacy/Crypto.swift` | CryptoKit AES-GCM seal/open + salted hash; key in Keychain |
| `Storage/Database.swift` | GRDB `DatabasePool`, app-support path, runs migrator |
| `Storage/Migrations.swift` | `v1_schema` — all 8 tables. **Referenced tables created first** (no forward FKs) |
| `Storage/Models.swift` | `AppFocus` GRDB record (snake_case CodingKeys); `.title` decrypts |
| `Storage/ActivityStore.swift` | Async read/write: open/close intervals, day intervals, week totals |
| `UI/DashboardModel.swift` | `@Observable` Day/Week state, date nav, derived totals |
| `UI/DashboardView.swift` | Swift Charts: Day Gantt (`BarMark xStart/xEnd`), Week stacked bars + totals |
| `UI/MenuPopoverView.swift` | Menubar dropdown |
| `Support/{DateUtils,Format}.swift` | local-day strings, Monday-week, duration/time formatting, per-app color |

## Schema (SQLite, snake_case)

`app_focus` is the spine (one row per (app, title) span; `ended_at NULL` = ongoing,
counted to `now` at query time). Others: `context_events` (browser/slack, planned),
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
- The `--open-dashboard` flag uses an AppKit `NSHostingView` window (test only).
  The real path is the menubar "Open Dashboard" button → SwiftUI `Window` scene.
- Don't commit/stage (user rule). Don't post reviews online.

## Status & next

Done: M0 skeleton, M1 app tracking, M2 (Accessibility only), M3 window titles,
plus the Dashboard (brought forward). Next per plan: M4 idle/sleep, M5 keystroke
metadata (CGEventTap + secure-field gate), M6 browser (Chrome+Safari+Arc/Brave/Edge)
& Slack context, M7 privacy engine, M8 rollups, M10 Claude narrative (`claude-opus-4-8`,
aggregates only), M11 auto-start + packaging. M9 dashboard is largely built.
