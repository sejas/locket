import SwiftUI

/// Process entry point. Intercepts `--selfcheck` before SwiftUI boots so the
/// binary can double as a headless verification gate; otherwise launches the app.
@main
enum Entry {
    static func main() {
        if CommandLine.arguments.contains("--selfcheck") {
            SelfCheck.run() // never returns
        }
        LocketApp.main()
    }
}

struct LocketApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuPopoverView()
                .environment(model)
        } label: {
            // Icon reflects state: tracking = existing checkmark, paused = xmark badge.
            Image(systemName: model.isPaused ? "clock.badge.xmark" : "clock.badge.checkmark")
        }
        .menuBarExtraStyle(.window)

        Window("Locket Dashboard", id: "dashboard") {
            DashboardView()
        }
        .defaultSize(width: 820, height: 560)
    }
}
