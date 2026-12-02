import Foundation

/// Finds the Claude Code CLI the same way for summaries, follow-ups, onboarding, Settings and `chrupio-mcp setup`:
/// the usual install paths first, then the user's login shell (npm, nvm, volta, bun and other installs on PATH).
/// Also names the few environment variables the claude process is given (proxies and certificates, never credentials).
public enum ClaudeCLI {
    public static func knownPaths(home: String) -> [String] {
        ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
    }

    /// The first usual install path that is executable; never starts a process.
    public static func known(home: String = NSHomeDirectory(),
                             isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> URL? {
        knownPaths(home: home).first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }

    /// The last line of the login shell's output (`lookupCommand`), when it is an absolute path to an executable.
    static func path(fromShell output: String, isExecutable: (String) -> Bool) -> URL? {
        guard let line = output.split(separator: "\n").last.map({ String($0).trimmingCharacters(in: .whitespaces) }),
              line.hasPrefix("/"), isExecutable(line) else { return nil }
        return URL(fileURLWithPath: line)
    }

    /// Known paths, then `shell()` (the login shell's answer to `lookupCommand`, or nil).
    public static func locate(home: String = NSHomeDirectory(),
                              isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
                              shell: @Sendable () async -> String? = loginShellOutput) async -> URL? {
        if let found = known(home: home, isExecutable: isExecutable) { return found }
        guard let output = await shell() else { return nil }
        return path(fromShell: output, isExecutable: isExecutable)
    }

    /// Prints the claude on PATH. `command -v` alone answers with the definition when the user has an alias or a
    /// function named claude, so the file is asked for first: `whence -p` in zsh, `type -P` in bash.
    static let lookupCommand = "whence -p claude 2>/dev/null || type -P claude 2>/dev/null || command -v claude"

    /// `lookupCommand` in an interactive login zsh, so PATH set in .zshrc/.zprofile counts. 10 s at most.
    @Sendable public static func loginShellOutput() async -> String? {
        guard let result = try? await ProcessRunner.run(URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lic", lookupCommand], timeout: 10),
              result.status == 0, !result.timedOut else { return nil }
        return result.stdout
    }

    // MARK: Environment passed on to claude

    /// Network plumbing only: proxies and extra certificates. Summaries run on the user's Claude subscription login
    /// and nothing else, so no variable that could change who is billed (API keys, tokens, endpoints, Bedrock, Vertex)
    /// is ever passed on. Nothing else of the app's or the shell's environment reaches the claude process.
    static let passedThroughNames: Set<String> = ["HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy",
                                                  "NODE_EXTRA_CA_CERTS"]

    /// Names that pick an account, a key, an endpoint or a cloud provider. Checked apart from the allow-list, so a
    /// name added there by mistake still never reaches claude.
    public static func changesBilling(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["ANTHROPIC_", "CLAUDE_CODE_USE_", "CLAUDE_CODE_OAUTH", "AWS_", "GOOGLE_", "GCLOUD_", "CLOUD_ML_", "VERTEX_", "BEDROCK_"]
            .contains { upper.hasPrefix($0) }
    }

    public static func isPassedThrough(_ name: String) -> Bool {
        passedThroughNames.contains(name) && !changesBilling(name)
    }

    /// The variables of `environment` that are passed on; empty values are left out.
    public static func passedThrough(_ environment: [String: String]) -> [String: String] {
        environment.filter { isPassedThrough($0.key) && !$0.value.isEmpty }
    }

    /// The passed-on variables in "NAME=value" lines; lines an interactive shell printed before them are ignored.
    static func environment(fromShell output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "="), isPassedThrough(String(line[..<equals])) else { continue }
            result[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        return passedThrough(result)
    }

    /// Prints only the passed-on names, so the shell's secrets never leave it.
    static var environmentCommand: String {
        "for name in \(passedThroughNames.sorted().joined(separator: " ")); do printf '%s=%s\\n' \"$name\" \"${(P)name}\"; done"
    }

    /// The proxy and certificate variables as an interactive login zsh has them (set in .zshrc/.zprofile): an app
    /// opened from Finder has none of them. A good answer is kept for 10 minutes; a failed one is asked again next time.
    @Sendable public static func loginShellEnvironment() async -> [String: String] {
        await LoginShellEnvironment.shared.values()
    }

    /// `environmentCommand` in an interactive login zsh; nil when the shell fails or is still running after `timeout`.
    @Sendable static func readLoginShellEnvironment(timeout: TimeInterval = 5) async -> [String: String]? {
        guard let output = await killableOutput(URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lic", environmentCommand], timeout: timeout) else { return nil }
        return environment(fromShell: output)
    }

    /// What `executable` printed, or nil when it failed, could not start or ran past `timeout`. A late child is
    /// killed outright with its whole group: an interactive shell ignores SIGTERM, and a summary must not wait on it.
    static func killableOutput(_ executable: URL, arguments: [String], timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let out = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            let state = ShellRead(continuation)
            out.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                // An empty read is the end of the output; the handler would otherwise be called for ever.
                if data.isEmpty { handle.readabilityHandler = nil; state.ended() } else { state.append(data) }
            }
            process.terminationHandler = { process in
                // A grandchild may still hold the pipe; half a second is enough for what the shell itself printed.
                state.waitForEnd(0.5)
                out.fileHandleForReading.readabilityHandler = nil
                state.finish(succeeded: process.terminationStatus == 0 && process.terminationReason == .exit)
            }
            do {
                try process.run()
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                state.finish(succeeded: false)
                return
            }
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning else { return }
                state.timeOut()
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
        }
    }
}

/// The output of one shell read, resumed once.
private final class ShellRead: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var timedOut = false
    private var continuation: CheckedContinuation<String?, Never>?
    private let end = DispatchSemaphore(value: 0)

    init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }

    func append(_ more: Data) { lock.withLock { data.append(more) } }
    func ended() { end.signal() }
    func waitForEnd(_ seconds: TimeInterval) { _ = end.wait(timeout: .now() + seconds) }
    func timeOut() { lock.withLock { timedOut = true } }

    func finish(succeeded: Bool) {
        let (waiting, result): (CheckedContinuation<String?, Never>?, String?) = lock.withLock {
            defer { continuation = nil }
            return (continuation, succeeded && !timedOut ? String(decoding: data, as: UTF8.self) : nil)
        }
        waiting?.resume(returning: result)
    }
}

/// Remembers the login shell's passed-on variables, so each summary call doesn't start a shell.
actor LoginShellEnvironment {
    static let shared = LoginShellEnvironment()
    /// How long a good answer is kept.
    static let lifetime: TimeInterval = 600

    private let read: @Sendable () async -> [String: String]?
    private let now: @Sendable () -> Date
    private var cached: (at: Date, values: [String: String])?

    init(read: @escaping @Sendable () async -> [String: String]? = { await ClaudeCLI.readLoginShellEnvironment() },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.read = read
        self.now = now
    }

    func values() async -> [String: String] {
        if let cached, now().timeIntervalSince(cached.at) < Self.lifetime { return cached.values }
        // A failed or hung shell is not remembered: the next call asks again.
        guard let values = await read() else {
            CoreLog.coordinator.info("the login shell could not be read for proxy settings; trying again next time")
            return [:]
        }
        // Names only; the values are never logged.
        CoreLog.coordinator.info("login shell sets \(values.keys.sorted().joined(separator: ", "), privacy: .public) for Claude Code")
        cached = (now(), values)
        return values
    }
}
