import Foundation
import CryptoKit
import GRDB

/// Headless verification gate, run via `Locket --selfcheck`.
///
/// Stands in for a unit-test target (Command Line Tools ships no test framework).
/// Each check prints PASS/FAIL; the process exits non-zero on any failure so it
/// can be used in scripts/CI.
enum SelfCheck {
    static func run() -> Never {
        var failures = 0

        func check(_ name: String, _ body: () throws -> Bool) {
            do {
                if try body() {
                    print("PASS  \(name)")
                } else {
                    print("FAIL  \(name)")
                    failures += 1
                }
            } catch {
                print("FAIL  \(name): \(error)")
                failures += 1
            }
        }

        check("migrations create all core tables") {
            let queue = try DatabaseQueue()
            try Database.migrator.migrate(queue)
            return try queue.read { db in
                for table in ["app_focus", "context_events", "keystroke_buckets",
                              "captured_text", "projects", "tag_rules",
                              "app_policies", "daily_summaries"] {
                    guard try db.tableExists(table) else { return false }
                }
                return true
            }
        }

        check("on-disk database opens and is migrated") {
            let db = try Database()
            return try db.pool.read { try $0.tableExists("app_focus") }
        }

        check("v2 migration adds last_seen_at") {
            let queue = try DatabaseQueue()
            try Database.migrator.migrate(queue)
            return try queue.read { db in
                try db.columns(in: "app_focus").contains { $0.name == "last_seen_at" }
            }
        }

        check("dangling close stamps last_seen_at, not sweep time") {
            let queue = try DatabaseQueue()
            try Database.migrator.migrate(queue)
            let started = 1_000.0, lastSeen = 4_600.0   // "crash" 1h after start
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO app_focus (started_at, bundle_id, app_name, is_idle, day, last_seen_at)
                    VALUES (?, 'test.bundle', 'Test', 0, '2026-01-01', ?)
                    """, arguments: [started, lastSeen])
                // The sweep (same SQL ActivityStore.closeDanglingIntervals runs):
                try db.execute(sql: "UPDATE app_focus SET ended_at = COALESCE(last_seen_at, started_at) WHERE ended_at IS NULL")
            }
            return try queue.read { db in
                let ended = try Double.fetchOne(db, sql: "SELECT ended_at FROM app_focus WHERE bundle_id = 'test.bundle'")
                return ended == lastSeen
            }
        }

        check("dangling close falls back to started_at when no heartbeat") {
            let queue = try DatabaseQueue()
            try Database.migrator.migrate(queue)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO app_focus (started_at, bundle_id, app_name, is_idle, day)
                    VALUES (2000.0, 'test.b2', 'Test2', 0, '2026-01-01')
                    """)
                try db.execute(sql: "UPDATE app_focus SET ended_at = COALESCE(last_seen_at, started_at) WHERE ended_at IS NULL")
            }
            return try queue.read { db in
                let ended = try Double.fetchOne(db, sql: "SELECT ended_at FROM app_focus WHERE bundle_id = 'test.b2'")
                return ended == 2000.0   // zero-length, not phantom time
            }
        }

        check("midnight boundary math: startOfDay flips the day string") {
            let now = Date()
            let boundary = DateUtils.startOfDay(now)
            let beforeMidnight = boundary.addingTimeInterval(-1)
            return DateUtils.dayString(boundary) == DateUtils.dayString(now)
                && DateUtils.dayString(beforeMidnight) != DateUtils.dayString(boundary)
        }

        check("crypto round-trip (ephemeral key, no Keychain)") {
            let key = SymmetricKey(size: .bits256)
            let blob = Crypto.seal("hello — ‹secret›", key: key)
            let wrongKey = SymmetricKey(size: .bits256)
            return Crypto.open(blob, key: key) == "hello — ‹secret›"
                && Crypto.open(blob, key: wrongKey) == nil   // wrong key must not decrypt
        }

        check("git HEAD parse: branch / detached / malformed") {
            ContextResolver.parseGitHead("ref: refs/heads/main\n") == "main"
                && ContextResolver.parseGitHead("ref: refs/heads/feat/x") == "feat/x"
                && ContextResolver.parseGitHead("3f8a2c91d\n") == nil      // detached
                && ContextResolver.parseGitHead("ref: refs/heads/") == nil
                && ContextResolver.parseGitHead("") == nil
        }

        check("git branch resolves in-process: repo walk-up + worktree gitdir file") {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
                .appendingPathComponent("locket-selfcheck-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }

            // Normal repo: .git directory, resolve from a nested subdir.
            let sub = tmp.appendingPathComponent("repo/src/deep")
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let gitDir = tmp.appendingPathComponent("repo/.git")
            try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
            try "ref: refs/heads/trunk\n".write(to: gitDir.appendingPathComponent("HEAD"),
                                                atomically: true, encoding: .utf8)
            guard ContextResolver.gitHeadBranch(at: sub.path) == "trunk" else { return false }

            // Worktree: .git is a file "gitdir: <abs path>".
            let wt = tmp.appendingPathComponent("wt")
            try fm.createDirectory(at: wt, withIntermediateDirectories: true)
            let wtGit = tmp.appendingPathComponent("gitdirs/wt1")
            try fm.createDirectory(at: wtGit, withIntermediateDirectories: true)
            try "ref: refs/heads/feature-1\n".write(to: wtGit.appendingPathComponent("HEAD"),
                                                    atomically: true, encoding: .utf8)
            try "gitdir: \(wtGit.path)\n".write(to: wt.appendingPathComponent(".git"),
                                                atomically: true, encoding: .utf8)
            guard ContextResolver.gitHeadBranch(at: wt.path) == "feature-1" else { return false }

            // Not a repo at all.
            return ContextResolver.gitHeadBranch(at: fm.temporaryDirectory.path) == nil
        }

        check("day chart domain: hour-clamped, never blows up sparse data") {
            let cal = Calendar.current
            let sod = DateUtils.startOfDay(Date())
            // Sparse just-after-midnight today: 48s of blocks at 00:00, now 00:21
            // → domain must be a full hour, not ~90 seconds.
            let d1 = DashboardModel.dayDomain(
                firstStart: sod.addingTimeInterval(10), lastEnd: sod.addingTimeInterval(58),
                day: sod, now: sod.addingTimeInterval(21 * 60))
            guard d1.lowerBound == sod,
                  d1.upperBound.timeIntervalSince(d1.lowerBound) >= 3600 else { return false }

            // Past day 09:12–17:40 → zoomed to 09:00–18:00.
            let pastDay = cal.date(byAdding: .day, value: -30, to: sod)!
            let d2 = DashboardModel.dayDomain(
                firstStart: pastDay.addingTimeInterval(9 * 3600 + 12 * 60),
                lastEnd: pastDay.addingTimeInterval(17 * 3600 + 40 * 60),
                day: pastDay, now: Date())
            guard d2.lowerBound == pastDay.addingTimeInterval(9 * 3600),
                  d2.upperBound == pastDay.addingTimeInterval(18 * 3600) else { return false }

            // No data → whole day.
            let d3 = DashboardModel.dayDomain(firstStart: nil, lastEnd: nil, day: pastDay, now: Date())
            return d3.lowerBound == DateUtils.startOfDay(pastDay)
                && d3.upperBound == DateUtils.endOfDay(pastDay)
        }

        check("v3 partial index exists for open rows") {
            let queue = try DatabaseQueue()
            try Database.migrator.migrate(queue)
            return try queue.read { db in
                try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM sqlite_master
                                  WHERE type = 'index' AND name = 'idx_focus_open')
                    """) ?? false
            }
        }

        print(failures == 0 ? "\nselfcheck: OK" : "\nselfcheck: \(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
