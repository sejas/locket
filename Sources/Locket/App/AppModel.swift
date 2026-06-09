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
        tracker.start()
    }
}
