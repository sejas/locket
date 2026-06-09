import SwiftUI

struct MenuPopoverView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "clock.badge.checkmark")
                Text("Locket").font(.headline)
                Spacer()
                Text(model.isPaused ? "Paused" : "Collecting")
                    .font(.caption)
                    .foregroundStyle(model.isPaused ? .orange : .green)
            }

            Divider()

            // Accessibility permission (needed for window titles)
            HStack(spacing: 8) {
                Circle()
                    .fill(model.permissions.accessibilityTrusted ? .green : .red)
                    .frame(width: 8, height: 8)
                Text("Accessibility")
                Spacer()
                if !model.permissions.accessibilityTrusted {
                    Button("Grant") {
                        model.permissions.requestAccessibility()
                        model.permissions.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                }
            }
            .font(.callout)
            if !model.permissions.accessibilityTrusted {
                Text("Window titles need Accessibility. Grant, then relaunch Locket.")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Divider()

            Button {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: "dashboard")
            } label: {
                Label("Open Dashboard", systemImage: "chart.bar.xaxis")
            }

            Toggle("Pause collection", isOn: $model.isPaused)
                .toggleStyle(.switch)
                .controlSize(.small)

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                Text("Database").font(.caption2).foregroundStyle(.secondary)
                Text(model.dbPath)
                    .font(.system(.caption2, design: .monospaced))
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }

            Button("Quit Locket") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(12)
        .frame(width: 300)
    }
}
