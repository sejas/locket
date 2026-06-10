import Foundation
import AppKit
import ApplicationServices
import Observation

/// Tracks and requests the TCC permissions Locket needs.
/// For now: Accessibility (window titles). Input Monitoring / Automation land in later milestones.
@Observable
@MainActor
final class PermissionManager {
    private(set) var accessibilityTrusted: Bool = AXIsProcessTrusted()

    private var timer: Timer?

    /// Poll grant state — TCC can flip while the app runs, and grants often
    /// take effect a moment after the user toggles the switch. Stops once
    /// granted: revocation requires a relaunch to matter anyway, and a forever
    /// 2s timer is a needless wakeup source.
    func startMonitoring() {
        refresh()
        guard !accessibilityTrusted else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = 1
        timer = t
    }

    func refresh() {
        accessibilityTrusted = AXIsProcessTrusted()
        if accessibilityTrusted {
            timer?.invalidate()
            timer = nil
        }
    }

    /// Show the system Accessibility prompt (adds Locket to the list, unchecked).
    /// Note: the grant usually needs an app relaunch before AX reads start working.
    func requestAccessibility() {
        // Literal avoids referencing the non-Sendable global `kAXTrustedCheckOptionPrompt`.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}
