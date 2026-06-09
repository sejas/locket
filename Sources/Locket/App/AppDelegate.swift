import SwiftUI
import AppKit

/// Test/automation harness: when launched with `--open-dashboard`, opens the
/// dashboard in a standalone window so it can be screenshotted headlessly.
/// The production path is the menu's "Open Dashboard" button + the Window scene.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        guard args.contains("--open-dashboard") else { return }
        let mode: DashboardModel.Mode = args.contains("--dashboard-week") ? .week : .day

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        w.title = "Locket Dashboard"
        w.contentView = NSHostingView(rootView: DashboardView(initialMode: mode))
        w.center()
        w.level = .floating // keep above other apps for headless screenshots
        w.makeKeyAndOrderFront(nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        self.window = w
    }
}
