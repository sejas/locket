import Foundation
import os

/// Central loggers. View with:
///   log stream --predicate 'subsystem == "com.sejas.locket"' --level info
enum Log {
    static let tracker = Logger(subsystem: "com.sejas.locket", category: "tracker")
    static let store = Logger(subsystem: "com.sejas.locket", category: "store")
    static let ui = Logger(subsystem: "com.sejas.locket", category: "ui")
    static let crypto = Logger(subsystem: "com.sejas.locket", category: "crypto")
}
