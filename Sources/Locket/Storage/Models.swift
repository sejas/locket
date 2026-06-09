import Foundation
import GRDB

/// A span of time the user spent in one (app, window-title) context.
/// `endedAt == nil` means the interval is still open (ongoing).
struct AppFocus: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "app_focus"

    var id: Int64?
    var startedAt: Double
    var endedAt: Double?
    var bundleId: String
    var appName: String
    var pid: Int?
    var titleEnc: Data?
    var titleHash: String?
    var isIdle: Bool
    var projectId: Int64?
    var day: String
    var lastSeenAt: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case bundleId = "bundle_id"
        case appName = "app_name"
        case pid
        case titleEnc = "title_enc"
        case titleHash = "title_hash"
        case isIdle = "is_idle"
        case projectId = "project_id"
        case day
        case lastSeenAt = "last_seen_at"
    }

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    /// Decrypted window title, if present.
    var title: String? { Crypto.open(titleEnc) }
}
