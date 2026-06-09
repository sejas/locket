import Foundation
import SwiftUI

enum Format {
    private static let hm: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    static func time(_ date: Date) -> String { hm.string(from: date) }

    /// "1h 23m", "12m", "45s".
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(sec)s"
    }

    static func hours(_ seconds: Double) -> Double { seconds / 3600 }
}

/// Stable color per app name (deterministic hue from a string hash).
enum AppColor {
    static func color(for name: String) -> Color {
        var h = 5381
        for b in name.utf8 { h = ((h << 5) &+ h) &+ Int(b) }
        let hue = Double(h.magnitude % 360) / 360.0   // magnitude: abs(Int.min) traps
        return Color(hue: hue, saturation: 0.55, brightness: 0.85)
    }
}
