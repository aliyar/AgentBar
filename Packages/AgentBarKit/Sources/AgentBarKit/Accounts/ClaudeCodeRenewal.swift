import Foundation

/// Has Claude Code renew its own sign-in, when the token it keeps has lapsed.
///
/// Claude Code's access token lasts a few hours and is renewed only by Claude Code, when
/// it runs. On a Mac where it runs now and then, the Keychain mostly holds a lapsed token,
/// and the account answers it with a 401. The app never renews the token itself: the
/// renewal hands out a new refresh token and retires the old one, and Claude Code, still
/// holding the old one, would be signed out. So Claude Code is run, briefly, out of sight,
/// and renews and stores the token the way it always does. CodexBar does the same
/// ("delegated refresh"), from its refresh button only; the app does it on its own as
/// well, held to one try a quarter of an hour.
public enum ClaudeCodeRenewal {
    /// How long a failed try keeps the next one away, unless a person asks.
    static let cooldown: TimeInterval = 15 * 60

    private static let state = RenewalState()

    /// Runs Claude Code until its sign-in is current again, and returns that sign-in. Nil
    /// when there is no `claude` to run, when the cooldown holds (and `manual` is false),
    /// or when Claude Code could not renew it - signed out, offline.
    public static func renew(manual: Bool, now: Date = .now) async -> Credentials.Claude? {
        guard await state.begin(manual: manual, now: now, cooldown: cooldown) else { return nil }
        guard let claude = await executable() else {
            Log.accounts.notice("claude sign-in lapsed; no claude command to renew it with")
            return nil
        }
        // The cheapest question first: no model is asked. Then a one-word prompt to the
        // smallest model, with nothing loaded and nothing saved, which renews the token on
        // its way out whatever the first one does.
        for (step, arguments) in attempts.enumerated() {
            _ = await ProcessRunner.run(claude, arguments: arguments, in: workingDirectory, timeout: 45)
            if let signIn = Credentials.claude(), !signIn.isExpired(at: Date()) {
                Log.accounts.notice("claude sign-in renewed by claude (step \(step + 1))")
                return signIn
            }
        }
        Log.accounts.notice("claude sign-in lapsed; claude did not renew it")
        return nil
    }

    static let attempts: [[String]] = [
        ["auth", "status", "--json"],
        ["-p", "--model", "haiku", "--tools", "", "--strict-mcp-config", "--no-session-persistence",
         "--settings", #"{"disableAllHooks":true}"#,
         "--system-prompt", "Reply with OK.", "OK"],
    ]

    /// An empty folder of the app's own, so the run reads no project's settings and
    /// leaves nothing in one.
    private static var workingDirectory: URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgentBar-claude", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: Finding `claude`

    /// The `claude` command, wherever it was installed. An app started from the Dock does
    /// not see the terminal's PATH, so the usual places are looked at first, then the
    /// login shell is asked once - nvm and the like are set up only there.
    static func executable(home: URL = HomeDirectory.url) async -> URL? {
        if let found = await state.executable, FileManager.default.isExecutableFile(atPath: found.path) { return found }
        let found = await locate(home: home)
        await state.remember(found)
        return found
    }

    static func candidates(home: URL) -> [URL] {
        var paths = [".local/bin/claude", ".claude/local/claude", ".npm-global/bin/claude", ".bun/bin/claude",
                     ".volta/bin/claude"].map { home.appendingPathComponent($0) }
        paths += ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].map { URL(fileURLWithPath: $0) }
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm.path)) ?? []
        // Newest Node first: the one a person last installed into.
        for version in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
            paths.append(nvm.appendingPathComponent(version).appendingPathComponent("bin/claude"))
        }
        return paths
    }

    private static func locate(home: URL) async -> URL? {
        if let found = candidates(home: home).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let result = await ProcessRunner.run(URL(fileURLWithPath: shell), arguments: ["-l", "-i", "-c", "command -v claude"],
                                             in: home, timeout: 10)
        // An interactive shell may print a greeting first; the answer is the last path.
        let path = result?.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") }
        guard let path, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }
}

private actor RenewalState {
    var lastTry: Date?
    var executable: URL?
    private var running = false

    /// Whether a try may start now; marks it started.
    func begin(manual: Bool, now: Date, cooldown: TimeInterval) -> Bool {
        guard !running else { return false }
        if !manual, let lastTry, now.timeIntervalSince(lastTry) < cooldown { return false }
        lastTry = now
        return true
    }

    func remember(_ url: URL?) { executable = url }
}

/// Runs a command to its end, or until the time is up, without holding a thread while it
/// waits.
enum ProcessRunner {
    struct Result { let status: Int32; let output: String }

    static func run(_ executable: URL, arguments: [String], in directory: URL, timeout: TimeInterval) async -> Result? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        // A script installed with npm starts with `env node`: the folder it is in usually
        // holds that node too.
        let folders = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                       "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        environment["PATH"] = (folders + [environment["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        return await withCheckedContinuation { continuation in
            let finished = Finished()
            do {
                try process.run()
            } catch {
                if finished.claim() { continuation.resume(returning: nil) }
                return
            }
            // Read to the end while it runs, so a full pipe never holds the command up.
            DispatchQueue.global().async {
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if finished.claim() {
                    continuation.resume(returning: Result(status: process.terminationStatus,
                                                          output: String(decoding: data, as: UTF8.self)))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard finished.claim() else { return }
                if process.isRunning { process.terminate() }
                continuation.resume(returning: nil)
            }
        }
    }

    /// The continuation is resumed once, by whichever of the end or the timeout comes first.
    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
}
