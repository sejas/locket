import Foundation

/// Active browser tab, resolved via AppleScript (Automation permission).
struct BrowserTab: Sendable {
    var title: String?
    var url: String?
    var host: String?
}

/// Rich context for the frontmost app:
/// - browsers → page title + URL
/// - iTerm → working dir + git branch + PR number
/// - everything else → the Accessibility window title
struct ResolvedContext: Sendable {
    var displayTitle: String?
    var browser: BrowserTab?
}

/// Resolves frontmost-app context off the main thread. AppleScript runs on the
/// actor's executor (NSAppleScript stays off main); git/gh run as subprocesses.
/// Everything is best-effort — any failure (no permission, no window, no repo)
/// degrades to the passed-in Accessibility title.
actor ContextResolver {
    // gh PR lookups are slow/networked — cache by "path\nbranch".
    private var prCache: [String: String] = [:]

    private static let chromiumBundles: Set<String> = [
        "com.brave.Browser", "com.google.Chrome", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
    ]

    func resolve(bundleId: String, axTitle: String?) -> ResolvedContext {
        if Self.chromiumBundles.contains(bundleId) {
            if let tab = chromiumTab(bundleId: bundleId) {
                return ResolvedContext(displayTitle: browserDisplay(tab) ?? axTitle, browser: tab)
            }
        } else if bundleId == "com.apple.Safari" {
            if let tab = safariTab() {
                return ResolvedContext(displayTitle: browserDisplay(tab) ?? axTitle, browser: tab)
            }
        } else if bundleId == "com.googlecode.iterm2" {
            if let term = iTermContext() {
                return ResolvedContext(displayTitle: term, browser: nil)
            }
        }
        return ResolvedContext(displayTitle: axTitle, browser: nil)
    }

    // MARK: - Browsers

    private func browserDisplay(_ tab: BrowserTab) -> String? {
        let parts = [tab.title, tab.host].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " — ")
    }

    private func chromiumTab(bundleId: String) -> BrowserTab? {
        let src = """
        tell application id "\(bundleId)"
            if (count of windows) is 0 then return ""
            set theTab to active tab of front window
            return (title of theTab) & "\\n" & (URL of theTab)
        end tell
        """
        return parseTab(runAppleScript(src))
    }

    private func safariTab() -> BrowserTab? {
        let src = """
        tell application id "com.apple.Safari"
            if (count of documents) is 0 then return ""
            return (name of front document) & "\\n" & (URL of front document)
        end tell
        """
        return parseTab(runAppleScript(src))
    }

    private func parseTab(_ raw: String?) -> BrowserTab? {
        guard let raw, !raw.isEmpty else { return nil }
        let lines = raw.components(separatedBy: "\n")
        let title = lines.first?.trimmingCharacters(in: .whitespaces)
        let url = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespaces) : nil
        let host = url.flatMap { URLComponents(string: $0)?.host }
        guard (title?.isEmpty == false) || (url?.isEmpty == false) else { return nil }
        return BrowserTab(title: title, url: url, host: host)
    }

    // MARK: - iTerm

    private func iTermContext() -> String? {
        let src = """
        tell application id "com.googlecode.iterm2"
            tell current session of current tab of current window
                return variable named "session.path"
            end tell
        end tell
        """
        guard var path = runAppleScript(src), !path.isEmpty, path != "Unknown" else { return nil }
        path = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        var parts: [String] = [abbreviate(path)]
        if let branch = gitBranch(path: path) {
            parts.append("⎇ \(branch)")
            if let pr = prNumber(path: path, branch: branch) {
                parts.append("PR #\(pr)")
            }
        }
        return parts.joined(separator: "  ·  ")
    }

    private func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let short = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        // Keep the last two components for brevity.
        let comps = (short as NSString).pathComponents.filter { $0 != "/" }
        return comps.suffix(2).joined(separator: "/")
    }

    private func gitBranch(path: String) -> String? {
        guard let out = runProcess("/usr/bin/git",
                                   ["-C", path, "rev-parse", "--abbrev-ref", "HEAD"],
                                   timeout: 1.5),
              !out.isEmpty, out != "HEAD" else { return nil }
        return out
    }

    private func prNumber(path: String, branch: String) -> String? {
        let key = "\(path)\n\(branch)"
        if let cached = prCache[key] { return cached.isEmpty ? nil : cached }
        // gh may be in Homebrew; resolve via env.
        let out = runProcess("/usr/bin/env",
                             ["gh", "pr", "view", "--json", "number", "--jq", ".number"],
                             cwd: path, timeout: 2.5)
        let value = (out?.allSatisfy(\.isNumber) == true) ? (out ?? "") : ""
        prCache[key] = value
        return value.isEmpty ? nil : value
    }

    // MARK: - Subprocess helpers

    private func runAppleScript(_ source: String) -> String? {
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let result = script.executeAndReturnError(&err)
        if err != nil { return nil }
        guard let value = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private func runProcess(_ launch: String, _ args: [String],
                            cwd: String? = nil, timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }

        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate(); return nil }

        let data = out.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
