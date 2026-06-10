import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

/// The collection spine: tracks the frontmost app + focused window title and
/// writes one `app_focus` interval per (app, resolved-context) span.
///
/// Accuracy invariants:
/// - An interval never spans sleep, lock, quit, pause, or idle: each of those
///   closes the open row at the correct boundary moment.
/// - An interval never crosses a local-day boundary (midnight rotation).
/// - The open row carries a heartbeat (`last_seen_at`) so a crash is closed at
///   the last-seen moment, not at next launch.
@MainActor
final class ActivityTracker {
    /// A frontmost-app sample before rich context resolution.
    private struct Probe: Equatable {
        var bundleId: String
        var appName: String
        var pid: Int
        var axTitle: String?
    }

    /// Everything needed to (re)open an interval for the current context.
    private struct OpenContext {
        var bundleId: String
        var appName: String
        var pid: Int
        var title: String?
    }

    /// Apps we resolve richer context for (browser URLs, terminal path/branch/PR).
    /// These re-resolve every poll so tab/dir changes rotate the interval even
    /// when Accessibility (window titles) is not granted.
    private static let resolvableBundles: Set<String> = [
        "com.brave.Browser", "com.google.Chrome", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.apple.Safari", "com.googlecode.iterm2",
    ]

    private static let pollInterval: TimeInterval = 3
    private static let idleThreshold: TimeInterval = 180
    /// Heartbeat every Nth tick (30s): a durable write per tick kept the disk
    /// from ever idling; the crash-close over-count bound becomes ~30s.
    private static let heartbeatEveryTicks = 10
    /// Re-resolve an unchanged resolvable probe every Nth tick (9s): browser
    /// AppleScript + iTerm reads are cross-process work, not per-tick work.
    /// Probe changes (app/title switch) still resolve immediately.
    private static let reResolveEveryTicks = 3

    private let store: ActivityStore
    private let permissions: PermissionManager
    private let resolver = ContextResolver()

    private var currentId: Int64?
    private var currentKey: String?       // resolved key: bundle + display title
    private var currentDay: String?       // open row's day, for midnight rotation
    private var currentContext: OpenContext?
    private var isIdleState = false       // open row is an is_idle row
    private var lastProbe: Probe?
    private var pollTimer: Timer?
    private var tickCount = 0             // paces heartbeat + re-resolve cadence
    private var suspended = false         // sleep / lock — poll stopped
    private var observers: [NSObjectProtocol] = []

    // Latest-wins serialization so rapid switches can't reorder DB writes.
    private var rotating = false
    private var queued: (Probe, Double)?

    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            isPaused ? suspendTracking(at: Date().timeIntervalSince1970) : captureNow()
        }
    }

    init(store: ActivityStore = ActivityStore(), permissions: PermissionManager) {
        self.store = store
        self.permissions = permissions
    }

    func start() {
        // Strictly sequential: sweep dangling rows BEFORE the first openInterval,
        // otherwise the sweep can close the brand-new row at ~0s (launch race).
        Task { @MainActor in
            do {
                try await store.closeDanglingIntervals()
            } catch {
                Log.tracker.error("dangling sweep failed: \(error)")
            }
            registerObservers()
            startPollTimer()
            captureNow()
        }
    }

    // MARK: - Observers & timer

    private func registerObservers() {
        let wsnc = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()
        let nc = NotificationCenter.default

        func onMain(_ handler: @escaping @MainActor @Sendable () -> Void) -> @Sendable (Notification) -> Void {
            { _ in Task { @MainActor in handler() } }
        }

        observers.append(wsnc.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                          object: nil, queue: .main,
                                          using: onMain { [weak self] in self?.captureNow() }))

        // Sleep / wake — an interval must never span sleep.
        observers.append(wsnc.addObserver(forName: NSWorkspace.willSleepNotification,
                                          object: nil, queue: .main,
                                          using: onMain { [weak self] in self?.suspend() }))
        observers.append(wsnc.addObserver(forName: NSWorkspace.didWakeNotification,
                                          object: nil, queue: .main,
                                          using: onMain { [weak self] in self?.resume() }))

        // Screen lock / unlock (lock without sleep is common).
        observers.append(dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                         object: nil, queue: .main,
                                         using: onMain { [weak self] in self?.suspend() }))
        observers.append(dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                         object: nil, queue: .main,
                                         using: onMain { [weak self] in self?.resume() }))

        // Quit: close synchronously — async Tasks are not guaranteed to run
        // before process exit.
        observers.append(nc.addObserver(forName: NSApplication.willTerminateNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeForTermination() }
        })
    }

    private func startPollTimer() {
        pollTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = 0.5
        pollTimer = t
    }

    // MARK: - Suspend / resume (sleep, lock, pause share the close path)

    private func suspend() {
        guard !suspended else { return }
        suspended = true
        pollTimer?.invalidate()
        pollTimer = nil
        suspendTracking(at: Date().timeIntervalSince1970)
    }

    private func resume() {
        guard suspended else { return }
        suspended = false
        startPollTimer()
        captureNow()
    }

    /// Close the open interval at `endedAt` and clear tracking state.
    private func suspendTracking(at endedAt: Double) {
        if let id = currentId {
            Task { [store] in
                do { try await store.closeInterval(id: id, endedAt: endedAt) }
                catch { Log.tracker.error("close on suspend failed: \(error)") }
            }
        }
        currentId = nil
        currentKey = nil
        currentDay = nil
        currentContext = nil
        isIdleState = false
        lastProbe = nil
        queued = nil
    }

    private func closeForTermination() {
        guard let id = currentId else { return }
        do { try store.closeIntervalSync(id: id, endedAt: Date().timeIntervalSince1970) }
        catch { Log.tracker.error("close on terminate failed: \(error)") }
        currentId = nil
    }

    // MARK: - Poll tick

    private func tick() {
        guard !isPaused, !suspended else { return }
        tickCount &+= 1
        let now = Date().timeIntervalSince1970

        // Heartbeat the open row (active or idle) so a crash closes accurately.
        // Every Nth tick only — each heartbeat is a durable WAL commit.
        if let id = currentId, tickCount % Self.heartbeatEveryTicks == 0 {
            Task { [store] in
                do { try await store.heartbeat(id: id, at: now) }
                catch { Log.tracker.error("heartbeat failed: \(error)") }
            }
        }

        handleIdleTransitions(now: now)
        guard !isIdleState else { return }

        rotateAtMidnightIfNeeded(now: now)
        captureNow()
    }

    /// System-wide seconds since the last input event (no TCC permission needed).
    private static func secondsSinceLastInput() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else {
            // Fallback: min over common input kinds.
            return [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]
                .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
                .min() ?? 0
        }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Enter idle: close the active row retroactively at the last-input moment
    /// and open an `is_idle` row from that instant (timeline shows the gap;
    /// totals exclude it). Exit idle: close the idle row, recapture.
    private func handleIdleTransitions(now: Double) {
        let idle = Self.secondsSinceLastInput()

        if !isIdleState, idle >= Self.idleThreshold, let ctx = currentContext {
            let idleStart = now - idle
            isIdleState = true
            let id = currentId
            currentId = nil
            currentKey = nil
            Task { @MainActor [store] in
                if let id {
                    do { try await store.closeInterval(id: id, endedAt: idleStart) }
                    catch { Log.tracker.error("close for idle failed: \(error)") }
                }
                let day = DateUtils.dayString(Date(timeIntervalSince1970: idleStart))
                let idleRow = AppFocus(
                    id: nil, startedAt: idleStart, endedAt: nil,
                    bundleId: ctx.bundleId, appName: ctx.appName, pid: ctx.pid,
                    titleEnc: nil, titleHash: nil,
                    isIdle: true, projectId: nil, day: day, lastSeenAt: now
                )
                // Re-check: user may have unpaused/slept between await points.
                guard self.isIdleState else { return }
                self.currentId = try? await store.openInterval(idleRow)
                self.currentDay = day
            }
        } else if isIdleState, idle < Self.idleThreshold {
            // Input resumed.
            isIdleState = false
            if let id = currentId {
                let endedAt = now - idle
                Task { [store] in
                    do { try await store.closeInterval(id: id, endedAt: endedAt) }
                    catch { Log.tracker.error("close idle row failed: \(error)") }
                }
            }
            currentId = nil
            currentKey = nil
            currentDay = nil
            captureNow()
        }
    }

    /// Keep the "interval never crosses a local day" invariant: at the first
    /// tick past midnight, close at the exact boundary and reopen the same
    /// context with started_at = boundary.
    private func rotateAtMidnightIfNeeded(now: Double) {
        let today = DateUtils.dayString(Date(timeIntervalSince1970: now))
        guard let openDay = currentDay, openDay != today,
              let id = currentId, let ctx = currentContext, !rotating else { return }

        let boundary = DateUtils.startOfDay(Date(timeIntervalSince1970: now)).timeIntervalSince1970
        currentId = nil
        currentDay = today
        Task { @MainActor [store] in
            do { try await store.closeInterval(id: id, endedAt: boundary) }
            catch { Log.tracker.error("midnight close failed: \(error)") }
            let row = AppFocus(
                id: nil, startedAt: boundary, endedAt: nil,
                bundleId: ctx.bundleId, appName: ctx.appName, pid: ctx.pid,
                titleEnc: Crypto.seal(ctx.title), titleHash: Crypto.hash(ctx.title),
                isIdle: false, projectId: nil, day: today, lastSeenAt: boundary
            )
            guard !self.isPaused, !self.suspended else { return }
            self.currentId = try? await store.openInterval(row)
        }
    }

    // MARK: - Capture & rotation

    func captureNow() {
        guard !isPaused, !suspended, !isIdleState else { return }
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let bundle = app.bundleIdentifier ?? "unknown"
        let name = app.localizedName ?? bundle
        let pid = Int(app.processIdentifier)
        let axTitle = permissions.accessibilityTrusted
            ? Self.focusedWindowTitle(pid: app.processIdentifier)
            : nil
        let probe = Probe(bundleId: bundle, appName: name, pid: pid, axTitle: axTitle)

        // Resolvable apps re-resolve on a slower cadence (URL/dir can change
        // with no app/title change); probe changes always resolve immediately.
        let reResolve = Self.resolvableBundles.contains(bundle)
            && tickCount % Self.reResolveEveryTicks == 0
        guard probe != lastProbe || reResolve else { return }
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

            // State may have flipped while resolving (pause, sleep, idle).
            guard !isPaused, !suspended, !isIdleState else { queued = nil; break }

            let display = resolved.displayTitle
            let finalKey = probe.bundleId + "\u{0}" + (display ?? "")
            guard finalKey != currentKey else { continue }   // nothing material changed

            if let id = currentId {
                do { try await store.closeInterval(id: id, endedAt: now) }
                catch { Log.tracker.error("close on rotate failed: \(error)") }
            }
            currentId = nil
            guard !isPaused, !suspended, !isIdleState else { break }

            let day = DateUtils.dayString(Date(timeIntervalSince1970: now))
            let focus = AppFocus(
                id: nil, startedAt: now, endedAt: nil,
                bundleId: probe.bundleId, appName: probe.appName, pid: probe.pid,
                titleEnc: Crypto.seal(display), titleHash: Crypto.hash(display),
                isIdle: false, projectId: nil, day: day, lastSeenAt: now
            )
            do {
                let id = try await store.openInterval(focus)
                currentId = id
                currentKey = finalKey   // only on success, so a failed insert retries
                currentDay = day
                currentContext = OpenContext(bundleId: probe.bundleId, appName: probe.appName,
                                             pid: probe.pid, title: display)

                // Structured browser context (full URL encrypted, host in clear).
                if let tab = resolved.browser {
                    try? await store.insertContextEvent(
                        focusId: id, kind: "browser_tab", ts: now, day: day,
                        urlHost: tab.host, urlEnc: Crypto.seal(tab.url), titleEnc: Crypto.seal(tab.title)
                    )
                }
            } catch {
                Log.tracker.error("open interval failed: \(error)")
            }
        }
    }

    // MARK: - Accessibility window title

    /// Focused window title of `pid` via the Accessibility API.
    /// Returns nil for apps that refuse AX or expose no title — a normal, frequent state.
    static func focusedWindowTitle(pid: pid_t) -> String? {
        let appEl = AXUIElementCreateApplication(pid)
        // Default AX messaging timeout is ~6s; a hung frontmost app would stall
        // our main thread for two calls' worth. Cap it.
        AXUIElementSetMessagingTimeout(appEl, 0.5)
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
