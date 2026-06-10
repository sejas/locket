import Foundation
import GRDB

/// Owns the on-disk SQLite store and runs migrations.
///
/// Free-text columns (titles, URLs, raw captured text) are stored as encrypted
/// `*_enc BLOB` via `Crypto`; numeric/aggregate columns stay cleartext for fast SQL.
final class Database: Sendable {
    let pool: DatabasePool
    let path: URL

    static let shared: Database = {
        do { return try Database() }
        catch { fatalError("Locket cannot open its database (disk full? permissions?): \(error)") }
    }()

    init() throws {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ).appendingPathComponent("Locket", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.path = support.appendingPathComponent("locket.sqlite")

        var config = Configuration()
        config.foreignKeysEnabled = true
        // WAL default is synchronous=FULL — an fsync per commit, i.e. per
        // heartbeat. NORMAL is durable-enough for WAL (sync on checkpoint)
        // and lets the disk idle.
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        self.pool = try DatabasePool(path: path.path, configuration: config)
        try Self.migrator.migrate(pool)
    }
}
