import Foundation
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

        print(failures == 0 ? "\nselfcheck: OK" : "\nselfcheck: \(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
