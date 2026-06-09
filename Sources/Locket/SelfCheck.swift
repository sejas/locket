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

        print(failures == 0 ? "\nselfcheck: OK" : "\nselfcheck: \(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
