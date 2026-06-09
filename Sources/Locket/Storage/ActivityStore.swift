import Foundation
import GRDB

/// Per-day app/app-name time totals (used by the week view).
struct DayAppTotal: Sendable {
    var day: String
    var appName: String
    var seconds: Double
}

/// Async read/write access to activity data. Safe to call off the main thread.
struct ActivityStore: Sendable {
    let pool: DatabasePool

    init(database: Database = .shared) { self.pool = database.pool }

    /// Insert a new open interval; returns its row id.
    func openInterval(_ focus: AppFocus) async throws -> Int64 {
        try await pool.write { db in
            var f = focus
            try f.insert(db)
            return f.id!
        }
    }

    /// Close an interval by setting its end timestamp.
    func closeInterval(id: Int64, endedAt: Double) async throws {
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE app_focus SET ended_at = ? WHERE id = ? AND ended_at IS NULL",
                arguments: [endedAt, id]
            )
        }
    }

    /// Synchronous close, for `applicationWillTerminate` — an async Task is not
    /// guaranteed to run before process exit.
    func closeIntervalSync(id: Int64, endedAt: Double) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE app_focus SET ended_at = ? WHERE id = ? AND ended_at IS NULL",
                arguments: [endedAt, id]
            )
        }
    }

    /// Bump the heartbeat on the open row (cheap WAL write, every poll tick).
    func heartbeat(id: Int64, at ts: Double) async throws {
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE app_focus SET last_seen_at = ? WHERE id = ? AND ended_at IS NULL",
                arguments: [ts, id]
            )
        }
    }

    /// Close any intervals left open from a previous run (crash / force-quit).
    /// Stamps each at its own last heartbeat (NOT the new launch time), so a
    /// quit→relaunch gap never counts as activity. Max over-count ≈ one poll period.
    func closeDanglingIntervals() async throws {
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE app_focus SET ended_at = COALESCE(last_seen_at, started_at) WHERE ended_at IS NULL"
            )
        }
    }

    /// Record a resolved browser/terminal context, linked to its focus interval.
    func insertContextEvent(focusId: Int64, kind: String, ts: Double, day: String,
                            urlHost: String?, urlEnc: Data?, titleEnc: Data?) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO context_events (focus_id, ts, kind, url_host, url_enc, title_enc, day)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [focusId, ts, kind, urlHost, urlEnc, titleEnc, day])
        }
    }

    /// All intervals for a local day, ordered by start.
    func dayIntervals(_ day: String) async throws -> [AppFocus] {
        try await pool.read { db in
            try AppFocus
                .filter(Column("day") == day)
                .order(Column("started_at"))
                .fetchAll(db)
        }
    }

    /// All intervals for one app across the given days (for the per-app detail drill-down).
    func intervalsForApp(_ appName: String, days: [String]) async throws -> [AppFocus] {
        guard !days.isEmpty else { return [] }
        return try await pool.read { db in
            try AppFocus
                .filter(days.contains(Column("day")) && Column("app_name") == appName)
                .order(Column("started_at"))
                .fetchAll(db)
        }
    }

    /// Per-day, per-app active-time totals across the given days (ongoing counted to `now`).
    func totals(days: [String], now: Double) async throws -> [DayAppTotal] {
        guard !days.isEmpty else { return [] }
        return try await pool.read { db in
            let placeholders = databaseQuestionMarks(count: days.count)
            var args: [any DatabaseValueConvertible] = [now]
            args.append(contentsOf: days)
            let rows = try Row.fetchAll(db, sql: """
                SELECT day, app_name, SUM(COALESCE(ended_at, ?) - started_at) AS secs
                FROM app_focus
                WHERE day IN (\(placeholders)) AND is_idle = 0
                GROUP BY day, app_name
                """, arguments: StatementArguments(args))
            return rows.map {
                DayAppTotal(day: $0["day"], appName: $0["app_name"], seconds: $0["secs"] ?? 0)
            }
        }
    }
}
