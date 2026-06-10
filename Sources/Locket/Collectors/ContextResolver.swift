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
    // gh PR lookups are slow/networked — cache by "path\nbranch" with a TTL so
    // a PR opened after the first check is picked up eventually.
    private var prCache: [String: (value: String, at: Date)] = [:]
    private static let prCacheTTL: TimeInterval = 15 * 60

    // Branch reads are cheap (one small file) but still cached so an iTerm
    // poll doesn't stat the filesystem every 3s.
    private var branchCache: [String: (value: String?, at: Date)] = [:]
    private static let branchCacheTTL: TimeInterval = 15

    // Compiled-once AppleScript per target — NSAppleScript(source:) recompiles
    // on every init, which is pure waste on a 3s poll.
    private var scriptCache: [String: NSAppleScript] = [:]

    private static let chromiumBundles: Set<String> = [
        "com.brave.Browser", "com.google.Chrome", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
    ]

    func resolve(bundleId: String, axTitle: String?) async -> ResolvedContext {
        if Self.chromiumBundles.contains(bundleId) {
            if let tab = chromiumTab(bundleId: bundleId) {
                return ResolvedContext(displayTitle: browserDisplay(tab) ?? axTitle, browser: tab)
            }
        } else if bundleId == "com.apple.Safari" {
            if let tab = safariTab() {
                return ResolvedContext(displayTitle: browserDisplay(tab) ?? axTitle, browser: tab)
            }
        } else if bundleId == "com.googlecode.iterm2" {
            if let term = await iTermContext() {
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
        return parseTab(runAppleScript(key: bundleId, src))
    }

    private func safariTab() -> BrowserTab? {
        let src = """
        tell application id "com.apple.Safari"
            if (count of documents) is 0 then return ""
            return (name of front document) & "\\n" & (URL of front document)
        end tell
        """
        return parseTab(runAppleScript(key: "com.apple.Safari", src))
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

    private func iTermContext() async -> String? {
        let src = """
        tell application id "com.googlecode.iterm2"
            tell current session of current tab of current window
                return variable named "session.path"
            end tell
        end tell
        """
        guard var path = runAppleScript(key: "com.googlecode.iterm2", src),
              !path.isEmpty, path != "Unknown" else { return nil }
        path = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        var parts: [String] = [abbreviate(path)]
        if let branch = gitBranch(path: path) {
            parts.append("⎇ \(branch)")
            if let pr = await prNumber(path: path, branch: branch) {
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

    /// Branch via an in-process read of `.git/HEAD` — deliberately NOT a `git`
    /// subprocess. When the cwd is under a TCC-protected folder (~/Documents,
    /// ~/Desktop, ~/Downloads), the first access shows a consent dialog that
    /// blocks the accessing process. A spawned `git` was killed by our timeout
    /// before the user could answer, so the choice was never persisted and every
    /// poll re-prompted in a loop. An in-process read stays alive through the
    /// dialog, the answer sticks, and the prompt appears exactly once.
    private func gitBranch(path: String) -> String? {
        if let cached = branchCache[path], Date().timeIntervalSince(cached.at) < Self.branchCacheTTL {
            return cached.value
        }
        let value = Self.gitHeadBranch(at: path)
        branchCache = branchCache.filter { Date().timeIntervalSince($0.value.at) < Self.branchCacheTTL }
        branchCache[path] = (value, Date())
        return value
    }

    /// Walk up from `path` to the repo root (like `git -C path`) and read HEAD.
    static func gitHeadBranch(at path: String) -> String? {
        var dir = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<64 {
            if let head = headContents(gitEntry: dir.appendingPathComponent(".git")) {
                return parseGitHead(head)
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
        return nil
    }

    private static func headContents(gitEntry: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitEntry.path, isDirectory: &isDir) else { return nil }
        var gitDir = gitEntry
        if !isDir.boolValue {
            // Worktree / submodule: `.git` is a file "gitdir: <path>".
            guard let line = try? String(contentsOf: gitEntry, encoding: .utf8),
                  line.hasPrefix("gitdir:") else { return nil }
            let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDir = raw.hasPrefix("/")
                ? URL(fileURLWithPath: raw)
                : gitEntry.deletingLastPathComponent().appendingPathComponent(raw).standardizedFileURL
        }
        return try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8)
    }

    /// "ref: refs/heads/foo" → "foo"; detached HEAD (raw sha) → nil.
    static func parseGitHead(_ head: String) -> String? {
        let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("ref:") else { return nil }
        let ref = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
        let prefix = "refs/heads/"
        guard ref.hasPrefix(prefix), ref.count > prefix.count else { return nil }
        return String(ref.dropFirst(prefix.count))
    }

    private func prNumber(path: String, branch: String) async -> String? {
        let key = "\(path)\n\(branch)"
        if let cached = prCache[key], Date().timeIntervalSince(cached.at) < Self.prCacheTTL {
            return cached.value.isEmpty ? nil : cached.value
        }
        // gh may be in Homebrew; resolve via env. Safe TCC-wise: we only get
        // here after the in-process HEAD read succeeded, so folder access is
        // already settled and the child won't trigger a consent dialog.
        let out = await Self.runProcess("/usr/bin/env",
                                        ["gh", "pr", "view", "--json", "number", "--jq", ".number"],
                                        cwd: path, timeout: 2.5)
        let value = (out?.allSatisfy(\.isNumber) == true) ? (out ?? "") : ""
        prCache = prCache.filter { Date().timeIntervalSince($0.value.at) < Self.prCacheTTL }
        prCache[key] = (value, Date())
        return value.isEmpty ? nil : value
    }

    // MARK: - Subprocess helpers

    /// NOTE: NSAppleScript is documented main-thread-only; running it on this
    /// actor's executor works in practice and keeps the main thread free.
    /// Accepted risk — if it ever misbehaves, switch to an `osascript` subprocess.
    private func runAppleScript(key: String, _ source: String) -> String? {
        let script: NSAppleScript
        if let cached = scriptCache[key] {
            script = cached
        } else {
            guard let fresh = NSAppleScript(source: source) else { return nil }
            scriptCache[key] = fresh
            script = fresh
        }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if err != nil { return nil }
        guard let value = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    /// Run a subprocess without blocking the actor: termination via handler +
    /// continuation, output read concurrently (a full pipe can't deadlock us),
    /// hard timeout via a detached killer task.
    private static func runProcess(_ launch: String, _ args: [String],
                                   cwd: String? = nil, timeout: TimeInterval) async -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice

        do { try p.run() } catch { return nil }

        // Drain stdout on a background thread so the child never blocks on a full pipe.
        let reader = Task.detached(priority: .utility) {
            out.fileHandleForReading.readDataToEndOfFile()
        }
        let killer = Task.detached(priority: .utility) { [weak p] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if let p, p.isRunning { p.terminate() }
        }

        let status: Int32 = await withCheckedContinuation { cont in
            p.terminationHandler = { proc in cont.resume(returning: proc.terminationStatus) }
        }
        killer.cancel()
        let data = await reader.value
        guard status == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
