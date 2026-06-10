import Foundation
import GRDB

extension Database {
    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()

        m.registerMigration("v1_schema") { db in
            // Referenced tables first (avoid forward FK references).
            try db.create(table: "projects") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("color", .text)
            }

            // Foreground app focus intervals — the always-on spine.
            try db.create(table: "app_focus") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("started_at", .double).notNull()
                t.column("ended_at", .double)
                t.column("bundle_id", .text).notNull()
                t.column("app_name", .text).notNull()
                t.column("pid", .integer)
                t.column("title_enc", .blob)          // AES-GCM(title)
                t.column("title_hash", .text)         // salted hash for grouping w/o decrypt
                t.column("is_idle", .boolean).notNull().defaults(to: false)
                t.column("project_id", .integer).references("projects")
                t.column("day", .text).notNull()      // 'YYYY-MM-DD' local
            }
            try db.create(index: "idx_focus_day", on: "app_focus", columns: ["day"])
            try db.create(index: "idx_focus_bundle_day", on: "app_focus", columns: ["bundle_id", "day"])

            // Browser tab / Slack channel context, change-triggered.
            try db.create(table: "context_events") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("focus_id", .integer).references("app_focus")
                t.column("ts", .double).notNull()
                t.column("kind", .text).notNull()     // 'browser_tab' | 'slack_channel'
                t.column("url_host", .text)
                t.column("url_enc", .blob)
                t.column("title_enc", .blob)
                t.column("channel", .text)
                t.column("workspace", .text)
                t.column("day", .text).notNull()
            }
            try db.create(index: "idx_ctx_day", on: "context_events", columns: ["day"])

            // Keystroke metadata buckets (no text by default).
            try db.create(table: "keystroke_buckets") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("focus_id", .integer).references("app_focus")
                t.column("bucket_start", .double).notNull()
                t.column("bucket_end", .double).notNull()
                t.column("key_count", .integer).notNull()
                t.column("backspace_count", .integer).notNull()
                t.column("nav_count", .integer).notNull()
                t.column("modifier_count", .integer).notNull()
                t.column("wpm_estimate", .double)
                t.column("bundle_id", .text).notNull()
                t.column("was_secure_skipped", .boolean).notNull().defaults(to: false)
                t.column("day", .text).notNull()
            }
            try db.create(index: "idx_keys_day", on: "keystroke_buckets", columns: ["day"])

            // Opt-in raw text only; redacted then encrypted.
            try db.create(table: "captured_text") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("focus_id", .integer).references("app_focus")
                t.column("ts", .double).notNull()
                t.column("text_enc", .blob).notNull()
                t.column("redaction_count", .integer).notNull()
                t.column("bundle_id", .text).notNull()
                t.column("day", .text).notNull()
            }

            try db.create(table: "tag_rules") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("project_id", .integer).references("projects")
                t.column("match_bundle_id", .text)
                t.column("match_regex", .text)
                t.column("priority", .integer).defaults(to: 0)
            }

            // Per-app capture policy + denylist.
            try db.create(table: "app_policies") { t in
                t.primaryKey("bundle_id", .text)
                t.column("capture_titles", .boolean).notNull().defaults(to: true)
                t.column("capture_urls", .boolean).notNull().defaults(to: true)
                t.column("store_url_full", .boolean).notNull().defaults(to: false)
                t.column("capture_keys", .boolean).notNull().defaults(to: true)
                t.column("capture_text", .boolean).notNull().defaults(to: false)
                t.column("is_denylisted", .boolean).notNull().defaults(to: false)
            }

            // Daily rollups + optional encrypted LLM narrative.
            try db.create(table: "daily_summaries") { t in
                t.primaryKey("day", .text)
                t.column("total_active_s", .double).notNull()
                t.column("total_idle_s", .double).notNull()
                t.column("app_breakdown_json", .text).notNull()
                t.column("project_breakdown_json", .text).notNull()
                t.column("context_switches", .integer).notNull()
                t.column("focus_score", .double)
                t.column("top_contexts_json", .text).notNull()
                t.column("keystroke_total", .integer).notNull()
                t.column("narrative_enc", .blob)
                t.column("narrative_model", .text)
                t.column("generated_at", .double)
            }
        }

        m.registerMigration("v2_heartbeat") { db in
            // Heartbeat: the poll tick bumps this on the open row so a crash/quit
            // can be closed at the last-seen moment instead of next-launch time.
            try db.alter(table: "app_focus") { t in
                t.add(column: "last_seen_at", .double)
            }
        }

        m.registerMigration("v3_open_row_index") { db in
            // Partial index: the launch-time dangling sweep matches only open
            // rows; without this it scans the whole ever-growing table.
            try db.execute(sql: "CREATE INDEX idx_focus_open ON app_focus(ended_at) WHERE ended_at IS NULL")
        }

        return m
    }
}
