import Foundation
import Observation

/// Top-level app state. Owns the permission manager and the activity tracker,
/// and starts collection on launch.
@Observable
@MainActor
final class AppModel {
    let database: Database
    let permissions = PermissionManager()
    let tracker: ActivityTracker

    var isPaused = false {
        didSet { tracker.isPaused = isPaused }
    }

    var dbPath: String { database.path.path }

    init(database: Database = .shared) {
        self.database = database
        self.tracker = ActivityTracker(permissions: permissions)
        permissions.startMonitoring()
        // A `--open-dashboard` process is a second, view-only instance (test
        // harness). It must NOT collect: its launch sweep would close the live
        // instance's open row and the two would double-write intervals.
        if !CommandLine.arguments.contains("--open-dashboard") {
            tracker.start()
        }
    }
}
