import Foundation
import AppKit
import ApplicationServices

/// The collection spine: tracks the frontmost app + focused window title and
/// writes one `app_focus` interval per (app, title) span.
///
/// Event-driven (NSWorkspace activation) plus a short poll so in-app title
/// changes (browser tabs, switching files) also rotate the interval.
@MainActor
final class ActivityTracker {
    /// A frontmost-app sample before rich context resolution.
    private struct Probe: Equatable {
        var bundleId: String
        var appName: String
        var pid: Int
        var axTitle: String?
    }

    /// Apps we resolve richer context for (browser URLs, terminal path/branch/PR).
    /// These re-resolve every poll so tab/dir changes rotate the interval even
    /// when Accessibility (window titles) is not granted.
    private static let resolvableBundles: Set<String> = [
        "com.brave.Browser", "com.google.Chrome", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.apple.Safari", "com.googlecode.iterm2",
    ]

    private let store: ActivityStore
    private let permissions: PermissionManager
    private let resolver = ContextResolver()

    private var currentId: Int64?
    private var currentKey: String?     // resolved key: bundle + display title
    private var lastProbe: Probe?
    private var pollTimer: Timer?

    // Latest-wins serialization so rapid switches can't reorder DB writes.
    private var rotating = false
    private var queued: (Probe, Double)?

    var isPaused = false {
        didSet { isPaused ? handlePause() : captureNow() }
    }

    init(store: ActivityStore = ActivityStore(), permissions: PermissionManager) {
        self.store = store
        self.permissions = permissions
    }

    func start() {
        // Close anything left open by a previous run (crash/quit).
        Task { try? await store.closeDanglingIntervals(endedAt: Date().timeIntervalSince1970) }

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(activeAppChanged),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)

        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.captureNow() }
        }
        captureNow()
    }

    @objc private func activeAppChanged() { captureNow() }

    private func handlePause() {
        let now = Date().timeIntervalSince1970
        if let id = currentId {
            Task { try? await store.closeInterval(id: id, endedAt: now) }
        }
        currentId = nil
        currentKey = nil
        lastProbe = nil
    }

    func captureNow() {
        guard !isPaused else { return }
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let bundle = app.bundleIdentifier ?? "unknown"
        let name = app.localizedName ?? bundle
        let pid = Int(app.processIdentifier)
        let axTitle = permissions.accessibilityTrusted
            ? Self.focusedWindowTitle(pid: app.processIdentifier)
            : nil
        let probe = Probe(bundleId: bundle, appName: name, pid: pid, axTitle: axTitle)

        // Resolvable apps re-resolve every poll (URL/dir can change with no app/title change).
        let resolvable = Self.resolvableBundles.contains(bundle)
        guard probe != lastProbe || resolvable else { return }
        lastProbe = probe

        queued = (probe, Date().timeIntervalSince1970)
        guard !rotating else { return }
        Task { @MainActor in await drainQueue() }
    }

    private func drainQueue() async {
        rotating = true
        defer { rotating = false }
        while let (probe, now) = queued {
            queued = nil

            // Off-main: browser URL via AppleScript, terminal path/branch/PR via git+gh.
            let resolved = await resolver.resolve(bundleId: probe.bundleId, axTitle: probe.axTitle)
            let display = resolved.displayTitle
            let finalKey = probe.bundleId + "\u{0}" + (display ?? "")
            guard finalKey != currentKey else { continue }   // nothing material changed

            if let id = currentId {
                try? await store.closeInterval(id: id, endedAt: now)
            }
            currentId = nil

            let day = DateUtils.dayString(Date(timeIntervalSince1970: now))
            let focus = AppFocus(
                id: nil, startedAt: now, endedAt: nil,
                bundleId: probe.bundleId, appName: probe.appName, pid: probe.pid,
                titleEnc: Crypto.seal(display), titleHash: Crypto.hash(display),
                isIdle: false, projectId: nil, day: day
            )
            let id = try? await store.openInterval(focus)
            currentId = id
            currentKey = finalKey

            // Structured browser context (full URL encrypted, host in clear).
            if let id, let tab = resolved.browser {
                try? await store.insertContextEvent(
                    focusId: id, kind: "browser_tab", ts: now, day: day,
                    urlHost: tab.host, urlEnc: Crypto.seal(tab.url), titleEnc: Crypto.seal(tab.title)
                )
            }
        }
    }

    // MARK: - Accessibility window title

    /// Focused window title of `pid` via the Accessibility API.
    /// Returns nil for apps that refuse AX or expose no title — a normal, frequent state.
    static func focusedWindowTitle(pid: pid_t) -> String? {
        let appEl = AXUIElementCreateApplication(pid)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else { return nil }
        let winEl = winRef as! AXUIElement
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winEl, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String, !title.isEmpty else { return nil }
        return title
    }
}
