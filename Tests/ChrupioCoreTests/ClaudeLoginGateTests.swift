import Foundation
@testable import ChrupioCore
import XCTest

/// What a fake `claude` needs to pass the login check before each `-p` call.
enum FakeClaudeLogin {
    static let help = "Usage: claude [options]\n\nCommands:\n  auth    Manage authentication\n  mcp     Configure MCP servers"
    static let status = #"{"loggedIn": true, "authMethod": "claude.ai", "email": "someone@example.com"}"#

    /// Shell lines for the top of a fake script: they answer the check and exit, so the rest only sees `-p` calls.
    static let script = """
    case "$1" in
      --help) printf '%s\\n' 'Commands:' '  auth    Manage authentication'; exit 0 ;;
      auth) printf '%s\\n' '{"loggedIn": true, "authMethod": "claude.ai"}'; exit 0 ;;
    esac
    \(printInit)
    """

    /// The first line of a `-p` stream: the subscription login, as Claude Code reports it.
    static let initLine = #"{"type":"system","subtype":"init","cwd":"/tmp","session_id":"x","apiKeySource":"none","model":"haiku"}"#
    static let printInit = "printf '%s\\n' '\(initLine)'"
}

/// No `claude -p` call starts without its own confirmed subscription login. Every `claude` here is a shell script in
/// a temp folder with its own home and config folder; its answers are invented.
@MainActor
final class ClaudeLoginGateTests: XCTestCase {
    private var folder: URL!
    private var fake: URL!
    private var home: URL!
    private var account: URL!

    private enum Request: CaseIterable { case summary, followUp }

    private static let unconfirmed = "Chrupio couldn't confirm your Claude subscription login, so it didn't send anything more. "
        + "Update Claude Code and check that you're signed in with your Claude plan."
    private static let couldNotStart = "Claude Code couldn't be started. Check that it opens in Terminal."

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-gate-\(UUID().uuidString)", isDirectory: true)
        home = folder.appendingPathComponent("home", isDirectory: true)
        account = folder.appendingPathComponent("account", isDirectory: true)
        fake = folder.appendingPathComponent("claude")
        for directory in [home!, account!] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        // Each call is logged with its environment. help.sh, auth.sh (auth-2.sh for the second check) and p.sh answer.
        try """
        #!/bin/sh
        dir="$(dirname "$0")"
        call="$*"
        for arg in "$@"; do if [ "$arg" = "-p" ]; then call="-p"; fi; done
        printf '%s\\n' "$call" >> "$dir/calls.txt"
        number=$(grep -cxF -e "$call" "$dir/calls.txt")
        env | sort > "$dir/env $call $number.txt"
        case "$call" in
          --help) . "$dir/help.sh" ;;
          "auth status") if [ -f "$dir/auth-$number.sh" ]; then . "$dir/auth-$number.sh"; else . "$dir/auth.sh"; fi ;;
          -p) if [ -f "$dir/init.sh" ]; then . "$dir/init.sh"; else \(FakeClaudeLogin.printInit); fi; cat > /dev/null; . "$dir/p.sh" ;;
          *) echo "unexpected call" >&2; exit 9 ;;
        esac
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try answer("help", FakeClaudeLogin.help)
        try answer("auth", FakeClaudeLogin.status)
        try answer("p", #"{"type":"result","is_error":false,"result":"Plain words, not JSON notes."}"#)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func answer(_ name: String, _ output: String, status: Int32 = 0) throws {
        try run(name, "cat <<'ANSWER'\n\(output)\nANSWER\nexit \(status)")
    }

    private func run(_ name: String, _ shell: String) throws {
        try (shell + "\n").write(to: folder.appendingPathComponent(name + ".sh"), atomically: true, encoding: .utf8)
    }

    private func setOAuthAccount(_ present: Bool) throws {
        for directory in [home!, account!] {
            let file = directory.appendingPathComponent(".claude.json")
            try? FileManager.default.removeItem(at: file)
            if present { try #"{"oauthAccount": {"emailAddress": "someone@example.com"}}"#.write(to: file, atomically: true, encoding: .utf8) }
        }
    }

    private func calls() -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("calls.txt"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func clearCalls() { try? FileManager.default.removeItem(at: folder.appendingPathComponent("calls.txt")) }

    private func claude() -> ClaudeSummarizer {
        var claude = ClaudeSummarizer(executable: fake, model: "claude-test", configDir: account.path, timeout: 30, home: home.path,
                                      workingDirectory: folder.appendingPathComponent("cwd", isDirectory: true))
        claude.appEnvironment = [:]
        // Never the developer's own login shell.
        claude.shellEnvironment = { [:] }
        return claude
    }

    private func meeting(lines: Int = 1) -> Meeting {
        let start = Date().addingTimeInterval(-3_600)
        var meeting = Meeting(title: "Weekly sync", platform: .meet, startedAt: start, endedAt: start.addingTimeInterval(600), status: .done)
        meeting.language = "en"
        meeting.segments = (0..<lines).map {
            TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 5, speaker: .me, text: "Line \($0) " + String(repeating: "x", count: 40))
        }
        return meeting
    }

    private func send(_ request: Request, _ claude: ClaudeSummarizer) async -> (any Error)? {
        do {
            switch request {
            case .summary: _ = try await claude.summarize(meeting())
            case .followUp: _ = try await claude.draftFollowUp(meeting())
            }
            return nil
        } catch {
            return error
        }
    }

    /// `expectedCalls` is checked after every one of the four runs.
    private func assertRefused(_ name: String, _ expected: ClaudeSummarizerError, timeout: TimeInterval = 10,
                               calls expectedCalls: [String]? = nil) async throws {
        for request in Request.allCases {
            for hasAccount in [false, true] {
                try setOAuthAccount(hasAccount)
                clearCalls()
                var claude = claude()
                claude.loginCheckTimeout = timeout
                let error = await send(request, claude)
                let label = "\(name), \(request), oauthAccount \(hasAccount)"
                XCTAssertEqual(error as? ClaudeSummarizerError, expected, label)
                XCTAssertFalse(calls().contains("-p"), "\(label): \(calls())")
                XCTAssertEqual(calls().first, "--help", label)
                if let expectedCalls { XCTAssertEqual(calls(), expectedCalls, label) }
            }
        }
    }

    // MARK: Refused

    func testNothingIsSentWhenHelpIsUnclear() async throws {
        let cases = [("crashes", "kill -SEGV $$"), ("fails", "echo 'Commands:'; echo '  mcp   Tools'; exit 1"),
                     ("prints nothing", "exit 0"), ("has no commands section", "echo 'Options: --print'; exit 0"),
                     ("has an empty commands section", "echo 'Commands:'; exit 0")]
        for (name, shell) in cases {
            try run("help", shell)
            try await assertRefused("help " + name, .loginUnconfirmed)
            XCTAssertEqual(calls(), ["--help"], name)
        }
    }

    func testNothingIsSentWhenHelpTimesOut() async throws {
        // It lists commands without `auth` first: a timeout still isn't an old CLI, even when the CLI exits 0 on being stopped.
        try run("help", "trap 'exit 0' TERM; echo 'Commands:'; echo '  mcp   Tools'; sleep 20")
        try await assertRefused("help times out", .loginUnconfirmed, timeout: 5, calls: ["--help"])
    }

    func testNothingIsSentWhenAuthStatusTimesOut() async throws {
        // The right answer, but not in time, even when the CLI exits 0 on being stopped.
        try run("auth", "trap 'exit 0' TERM; echo '\(FakeClaudeLogin.status)'; sleep 20")
        // The limit is for `--help` too, so it has to be long enough for that on a busy Mac.
        try await assertRefused("auth status times out", .loginUnconfirmed, timeout: 5, calls: ["--help", "auth status"])
    }

    func testNothingIsSentWhenAuthStatusIsUnclear() async throws {
        try run("auth", "echo '\(FakeClaudeLogin.status)'; kill -SEGV $$")
        try await assertRefused("crashes", .loginUnconfirmed)
        let answers: [(String, String, Int32)] = [
            ("garbage", "something else", 0),
            ("no output", "", 0),
            ("unknown command", "error: unknown command 'auth'", 2),
            ("loggedIn true but a failed run", FakeClaudeLogin.status, 1),
            ("another method and a failed run", #"{"loggedIn": true, "authMethod": "api_key"}"#, 1),
            ("loggedIn false but a successful run", #"{"loggedIn": false, "authMethod": "none"}"#, 0),
            ("no authMethod", #"{"loggedIn": true}"#, 0),
            ("null authMethod", #"{"loggedIn": true, "authMethod": null}"#, 0),
            ("authMethod not text", #"{"loggedIn": true, "authMethod": ["claude.ai"]}"#, 0),
            ("loggedIn a number", #"{"loggedIn": 1, "authMethod": "claude.ai"}"#, 0),
            ("loggedIn as text", #"{"loggedIn": "true", "authMethod": "claude.ai"}"#, 0),
            ("no loggedIn", #"{"authMethod": "claude.ai"}"#, 0),
            ("cut off around a good answer", #"{"last": {"loggedIn": true, "authMethod": "claude.ai"}"#, 0),
            ("two answers", FakeClaudeLogin.status + "\n" + #"{"loggedIn": false}"#, 0),
            ("another answer first, indented", "  {\"loggedIn\": false}\n" + FakeClaudeLogin.status, 0),
            ("another answer first, after a word", #"Status: {"loggedIn": true, "authMethod": "api_key"}"# + "\n" + FakeClaudeLogin.status, 0),
            ("a message first", "Not logged in\n" + FakeClaudeLogin.status, 0),
            ("an unclosed list first", "[\n" + FakeClaudeLogin.status, 0),
            ("an unclosed object first", "  {\"last\":\n" + FakeClaudeLogin.status, 0),
            ("a banner before a logged-out answer", "Claude Code 9.9.9\n" + #"{"loggedIn": false}"#, 1),
            ("a list around the answer", "[" + FakeClaudeLogin.status + "]", 0),
            ("a value that isn't JSON", #"{"loggedIn": true, "authMethod": "claude.ai", "orgName": "\q"}"#, 0),
            ("authMethod twice", #"{"loggedIn":true,"authMethod":"claude.ai","authMethod":"api_key"}"#, 0),
            ("authMethod twice, the other first", #"{"loggedIn":true,"authMethod":"api_key","authMethod":"claude.ai"}"#, 0),
            ("authMethod twice, the same", #"{"loggedIn":true,"authMethod":"claude.ai","authMethod":"claude.ai"}"#, 0),
            ("loggedIn twice", #"{"loggedIn":true,"loggedIn":false,"authMethod":"claude.ai"}"#, 0),
            ("loggedIn twice, false first", #"{"loggedIn":false,"loggedIn":true,"authMethod":"claude.ai"}"#, 0),
            ("loggedIn twice, logged out", #"{"loggedIn":false,"loggedIn":true}"#, 1),
            ("loggedIn twice, one escaped", #"{"loggedIn":true,"authMethod":"claude.ai","logged\u0049n":false}"#, 0),
            ("authMethod twice, one escaped", #"{"loggedIn":true,"authMethod":"claude.ai","\u0061uthMethod" : "api_key"}"#, 0),
            ("authMethod twice, around other values",
             #"{"loggedIn":true,"authMethod":"claude.ai","org":{"name":"a \"}, {\\"},"list":[{"a":1}],"authMethod":"api_key"}"#, 0),
        ]
        for (name, output, status) in answers {
            try answer("auth", output, status: status)
            try await assertRefused(name, .loginUnconfirmed)
            XCTAssertEqual(calls(), ["--help", "auth status"], name)
        }
        for message in ["Not logged in", "Error: you are NOT LOGGED IN."] {
            try run("auth", "echo '\(message)' >&2; echo '\(FakeClaudeLogin.status)'")
            try await assertRefused("stderr: " + message, .loginUnconfirmed)
        }
    }

    /// Foundation's JSON parsers accept all of these.
    func testAnAnswerThatIsNotStrictUTF8JSONIsRefused() async throws {
        let good = #""loggedIn":true,"authMethod":"claude.ai""#
        let answers: [(String, Data?)] = [
            ("trailing comma", "{\(good),}".data(using: .utf8)),
            ("trailing comma before whitespace", "{\(good) , \n\t}".data(using: .utf8)),
            ("trailing comma in a list", "{\(good),\"x\":[1,]}".data(using: .utf8)),
            ("trailing comma in a nested object", "{\(good),\"x\":{\"a\":1 , }}".data(using: .utf8)),
            ("BOM", "\u{FEFF}{\(good)}".data(using: .utf8)),
            ("authMethod twice in UTF-16LE", "{\(good),\"authMethod\":\"api_key\"}".data(using: .utf16LittleEndian)),
            ("authMethod twice in UTF-16BE", "{\(good),\"authMethod\":\"api_key\"}".data(using: .utf16BigEndian)),
            ("one answer in UTF-16LE", "{\(good)}".data(using: .utf16LittleEndian)),
        ]
        // From a file: a shell script can't hold NUL bytes.
        try run("auth", "cat \"$dir/answer.txt\"")
        for (name, data) in answers {
            try XCTUnwrap(data, name).write(to: folder.appendingPathComponent("answer.txt"))
            try await assertRefused(name, .loginUnconfirmed)
            XCTAssertEqual(calls(), ["--help", "auth status"], name)
        }
    }

    /// Read as UTF-8, UTF-16 has a NUL between the letters, so the phrase can't be found.
    func testAGoodAnswerWithUTF16OnStderrIsRefused() async throws {
        // From a file: a shell script can't hold NUL bytes.
        try run("auth", "cat \"$dir/stderr.txt\" >&2; echo '\(FakeClaudeLogin.status)'")
        for (name, encoding) in [("UTF-16LE", String.Encoding.utf16LittleEndian), ("UTF-16BE", .utf16BigEndian)] {
            try XCTUnwrap("Not logged in".data(using: encoding), name).write(to: folder.appendingPathComponent("stderr.txt"))
            try await assertRefused("stderr in " + name, .loginUnconfirmed)
            XCTAssertEqual(calls(), ["--help", "auth status"], name)
        }
    }

    /// SIGHUP is 1, the exit status for logged out.
    func testACommandKilledByASignalIsUnconfirmedNotLoggedOut() async throws {
        for output in ["echo '{\"loggedIn\": false}'", "echo 'Not logged in' >&2"] {
            try run("auth", output + "; kill -HUP $$")
            try await assertRefused(output, .loginUnconfirmed)
        }
    }

    func testNothingIsSentOnAnotherLoginMethod() async throws {
        for method in ["api_key", "console", "oauth_token", "bedrock", "vertex", "foundry", "Claude.ai", "claude.ai "] {
            try answer("auth", #"{"loggedIn": true, "authMethod": "\#(method)"}"#)
            try await assertRefused(method, .notLoggedIn)
        }
    }

    func testNothingIsSentWhenLoggedOut() async throws {
        try answer("auth", #"{"loggedIn": false, "authMethod": "none"}"#, status: 1)
        try await assertRefused("loggedIn false", .notLoggedIn)
        try run("auth", "echo 'Not logged in' >&2; exit 1")
        try await assertRefused("a message", .notLoggedIn)
        try run("auth", "echo 'NOT LOGGED IN' >&2; exit 1")
        try await assertRefused("an uppercase message", .notLoggedIn)
    }

    func testAnOldCLIWithoutTheAuthCommandIsOutdated() async throws {
        let helps = [
            ("no auth command", "Commands:\n  mcp    Configure MCP servers\n  update    Install updates"),
            ("auth in a wrapped description",
             "Commands:\n  mcp           Configure servers\n  setup-token   Set up a long-lived\n                auth token"),
            ("auth in a wrapped description, in columns",
             "Commands:\n  mcp           Configure servers\n  setup-token   Set up a token for\n                auth    and more"),
            ("auth in a later section", "Commands:\n  mcp   Tools\n\nExamples:\n  auth  something"),
            ("auth in a later section, no blank line", "Commands:\n  mcp   Tools\nExamples:\n  auth  something"),
            ("auth in an earlier section", "Arguments:\n  auth  something\n\nCommands:\n  mcp   Tools"),
            ("a longer name", "Commands:\n  auth-helper   Something else"),
        ]
        for (name, help) in helps {
            try answer("help", help)
            try await assertRefused(name, .outdated("no auth command"))
            XCTAssertEqual(calls(), ["--help"], name)
        }
    }

    /// An old CLI may take `auth status` as a prompt, so it only runs when `auth` is clearly a command.
    func testOnlyHelpRunsWhenTheCommandListIsUnclear() async throws {
        let helps = [
            ("text at the names' indentation", "Commands:\n  mcp   Configure servers with an\n  auth token"),
            ("a name without a description", "Commands:\n  mcp   Tools\n  auth"),
            ("a heading at the names' indentation", "Commands:\n  mcp   Tools\n  Examples:\n  auth  something"),
            ("less indentation than the first name", "Commands:\n      mcp   Tools\n  auth  Manage authentication"),
            ("unindented text in the list", "Commands:\n  mcp   Configure\nservers\n  auth  Manage authentication"),
            ("indented text after a gap", "Commands:\n  mcp   Tools\n\n  auth  Manage authentication"),
            ("two lists", "Commands:\n  mcp   Tools\n\nCommands:\n  auth  Manage authentication"),
            ("an indented heading", "Options:\n  Commands:\n    auth  Manage authentication"),
            ("auth only as another command's alias", "Commands:\n  login|auth  Log in"),
            ("tabs", "Commands:\n\tauth\tManage authentication"),
        ]
        for (name, help) in helps {
            try answer("help", help)
            try await assertRefused(name, .loginUnconfirmed)
            XCTAssertEqual(calls(), ["--help"], name)
        }
    }

    func testACommandThatCannotStartIsSaidToBeThat() async throws {
        try Data([0xCA, 0xFE, 0x00, 0x01]).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        for request in Request.allCases {
            let error = await send(request, claude())
            XCTAssertEqual(error as? ClaudeSummarizerError, .checkNotStarted)
            XCTAssertEqual(error?.localizedDescription, Self.couldNotStart)
        }
    }

    /// Settings may show "logged in" for an answer that doesn't let a call start.
    func testWhatSettingsShowsIsNotPermissionToSend() async throws {
        setenv("CHRUPIO_GATE_TEST", "inherited", 1)
        defer { unsetenv("CHRUPIO_GATE_TEST") }
        // A failed help goes straight to the config file; otherwise `auth status` is asked too.
        let both = ["--help", "auth status"]
        let cases: [(String, String, Int32, [String])] = [("help", "broken", 1, ["--help"]), ("auth", "garbage", 0, both),
                                                          ("auth", #"{"loggedIn": true}"#, 0, both),
                                                          ("auth", FakeClaudeLogin.status + "\nTip: run claude doctor", 0, both)]
        for (name, output, status, expectedCalls) in cases {
            try answer("help", FakeClaudeLogin.help)
            try answer(name, output, status: status)
            try setOAuthAccount(true)
            clearCalls()
            let fake = fake!, folder = folder!
            let environment = ["HOME": home.path, "CLAUDE_CONFIG_DIR": account.path, "PATH": "/usr/bin:/bin"]
            let shown = await ClaudeReadiness.check(configFile: account.appendingPathComponent(".claude.json")) { arguments in
                try? await ProcessRunner.run(fake, arguments: arguments, environment: environment, inheritEnvironment: false,
                                             directory: folder, timeout: 10)
            }
            XCTAssertEqual(shown.login, .loggedIn, output)
            XCTAssertEqual(calls(), expectedCalls, output)
            // The environment itself stays out of the failure messages.
            for call in calls() {
                let saved = try String(contentsOf: folder.appendingPathComponent("env \(call) 1.txt"), encoding: .utf8)
                let hasHome = saved.contains("HOME=\(home.path)\n"), hasConfig = saved.contains("CLAUDE_CONFIG_DIR=\(account.path)\n")
                let inherits = saved.contains("CHRUPIO_GATE_TEST=")
                // /var is a link to /private/var, and either may be saved.
                let inFolder = ["", "/private"].contains { saved.contains("\nPWD=\($0)\(folder.path)\n") }
                XCTAssertTrue(hasHome, "\(call): not the temporary home")
                XCTAssertTrue(hasConfig, "\(call): not the temporary config folder")
                XCTAssertFalse(inherits, "\(call): the test's own environment")
                XCTAssertTrue(inFolder, "\(call): not the temporary working folder")
            }
            try await assertRefused(output, .loginUnconfirmed)
        }
    }

    // MARK: Sent

    /// A CLI that reads its stdin must find it empty, not wait on the app's own.
    func testTheCheckGetsAnEmptyStdin() async throws {
        try run("help", "cat > /dev/null; cat <<'ANSWER'\n\(FakeClaudeLogin.help)\nANSWER")
        try run("auth", "cat > /dev/null; echo '\(FakeClaudeLogin.status)'")
        // This process's stdin becomes a pipe that stays open, so a command that gets it waits until its timeout.
        let open = Pipe()
        let original = dup(STDIN_FILENO)
        XCTAssertGreaterThanOrEqual(original, 0)
        XCTAssertEqual(dup2(open.fileHandleForReading.fileDescriptor, STDIN_FILENO), STDIN_FILENO)
        defer {
            dup2(original, STDIN_FILENO)
            close(original)
            try? open.fileHandleForWriting.close()
        }
        var claude = claude()
        claude.loginCheckTimeout = 5
        let error = await send(.followUp, claude)
        XCTAssertNil(error)
        XCTAssertEqual(calls(), ["--help", "auth status", "-p"])
    }

    func testAConfirmedLoginSendsWithTheCheckedConfigFolderAndEnvironment() async throws {
        try answer("p", #"{"type":"result","is_error":false,"result":"","structured_output":{"tldr":"Done.","people":[],"decisions":[],"action_items":[]}}"#)
        for request in Request.allCases {
            clearCalls()
            var claude = claude()
            claude.appEnvironment = ["ANTHROPIC_API_KEY": "app-secret", "CLAUDE_CODE_USE_BEDROCK": "1", "NO_PROXY": "localhost"]
            // A different answer each time: the check and its call must share one.
            let reads = CallCounter()
            claude.shellEnvironment = { ["HTTPS_PROXY": "http://proxy-\(reads.next())", "AWS_PROFILE": "shell-secret"] }
            let error = await send(request, claude)
            XCTAssertNil(error, "\(request)")
            XCTAssertEqual(calls(), ["--help", "auth status", "-p"], "\(request)")
            let environments = try calls().map { try String(contentsOf: folder.appendingPathComponent("env \($0) 1.txt"), encoding: .utf8) }
            XCTAssertEqual(Set(environments).count, 1, "\(request): \(environments)")
            let environment = try XCTUnwrap(environments.first)
            XCTAssertTrue(environment.contains("CLAUDE_CONFIG_DIR=\(account.path)\n"), environment)
            XCTAssertTrue(environment.contains("HOME=\(home.path)\n"), environment)
            XCTAssertTrue(environment.contains("HTTPS_PROXY=http://proxy-1\n"), environment)
            XCTAssertTrue(environment.contains("NO_PROXY=localhost\n"), environment)
            XCTAssertFalse(environment.contains("secret") || environment.contains("CLAUDE_CODE_USE_"), environment)
        }
    }

    func testABannerBeforeTheAnswerIsRefused() async throws {
        try answer("auth", "Claude Code 9.9.9 (invented banner) {beta}\n{\n  \"loggedIn\": true,\n  \"authMethod\": \"claude.ai\"\n}")
        try await assertRefused("banner", .loginUnconfirmed)
        XCTAssertEqual(calls(), ["--help", "auth status"])
    }

    private func assertSent(_ name: String) async {
        clearCalls()
        let error = await send(.followUp, claude())
        XCTAssertNil(error, name)
        XCTAssertEqual(calls(), ["--help", "auth status", "-p"], name)
    }

    func testAClearAnswerIsAccepted() async throws {
        let answers = [
            ("several lines", "{\n  \"loggedIn\": true,\n  \"authMethod\": \"claude.ai\"\n}"),
            ("whitespace around it", "\n \t " + FakeClaudeLogin.status + " \n\n"),
            ("the same keys deeper down",
             #"{"a": {"loggedIn": false, "authMethod": "x"}, "b": [{"loggedIn": false}], "loggedIn": true, "authMethod": "claude.ai"}"#),
            ("commas and brackets in text", #"{"loggedIn": true, "authMethod": "claude.ai", "a": ",}", "b": [",]", "\", }"], ",]": "{,"}"#),
            ("the same words as values", #"{"loggedIn": true, "authMethod": "claude.ai", "a": "loggedIn", "b": ["authMethod", "\"authMethod\":"]}"#),
        ]
        for (name, output) in answers {
            try answer("auth", output)
            await assertSent(name)
        }
        try run("auth", "echo 'Update available: 9.9.9. You are logged in.' >&2; echo '\(FakeClaudeLogin.status)'")
        await assertSent("another message on stderr")
        try run("auth", "echo '⚠ Dostępna aktualizacja: 9.9.9' >&2; echo '\(FakeClaudeLogin.status)'")
        await assertSent("a message on stderr that isn't ASCII")
    }

    func testCurrentHelpIsAccepted() async throws {
        try answer("help", """
        Usage: claude [options] [command] [prompt]

        Arguments:
          prompt                            Your prompt

        Options:
          -p, --print                       Print response and exit. Commands: see
                                            below

        Commands:
          agents [options]                  Manage background agents
          plugin|plugins                    Manage plugins
          auth                              Manage authentication
          doctor                            Check the updater. It skips the trust dialog and
                                            auth checks
          help [command]
          install [options] [target]        Install a build. Use [target] to pick
                                            a version
          add <name> <url> [args...]        Add a server
          update|upgrade                    Check for updates
        """)
        await assertSent("the whole list")
        for line in ["auth|login  Manage authentication", "auth [options] [command]  Manage authentication"] {
            try answer("help", "Commands:\n  mcp   Tools\n  \(line)\n\nExamples:\n  claude mcp list")
            await assertSent(line)
        }
    }

    // MARK: Long transcripts

    private func inParts() -> ClaudeSummarizer {
        var claude = claude()
        claude.singleCallCharacters = 100
        claude.partCharacters = 120
        return claude
    }

    /// The replies aren't JSON notes, so every part and the final summary are also asked for again as plain text.
    func testEveryCallOfALongSummaryHasItsOwnCheck() async throws {
        var claude = inParts()
        claude.singleCallCharacters = 300
        let long = meeting(lines: 6)
        let parts = Summarizer.split(TranscriptFormatter.plainText(long.segments), maxCharacters: claude.partCharacters).count
        XCTAssertGreaterThan(parts, 1)
        _ = try await claude.summarize(long)
        let sent = calls().filter { $0 == "-p" }.count
        XCTAssertGreaterThanOrEqual(sent, parts * 2 + 2, "\(calls())")
        XCTAssertEqual(calls(), (0..<sent).flatMap { _ in ["--help", "auth status", "-p"] })
    }

    /// Notes too long for the final call are condensed first, in calls known by their system prompt.
    func testACondensingCallHasItsOwnCheck() async throws {
        let system = folder.appendingPathComponent("condense-system.txt"), log = folder.appendingPathComponent("condensing.txt")
        try Prompts.condenseSystem(language: "en").write(to: system, atomically: true, encoding: .utf8)
        try run("p", """
        result='Plain words, not JSON notes.'
        for arg in "$@"; do
          if [ "$arg" = "$(cat "$dir/condense-system.txt")" ]; then echo "$number" >> "$dir/condensing.txt"; result=ok; fi
        done
        echo "{\\"type\\":\\"result\\",\\"is_error\\":false,\\"result\\":\\"$result\\"}"
        """)
        var claude = inParts()
        claude.singleCallCharacters = 300
        let long = meeting(lines: 6)
        _ = try await claude.summarize(long)
        let sent = calls().filter { $0 == "-p" }.count
        XCTAssertEqual(calls(), (0..<sent).flatMap { _ in ["--help", "auth status", "-p"] })
        let condensing = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { Int($0) }
        let first = try XCTUnwrap(condensing.first)
        XCTAssertGreaterThan(first, 1, "after the parts")
        XCTAssertLessThan(first, sent, "before the final call")

        // The same summary again, with an unclear check before its first condensing call.
        clearCalls()
        try FileManager.default.removeItem(at: log)
        try answer("auth-\(first)", "garbage")
        do {
            _ = try await claude.summarize(long)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? ClaudeSummarizerError, .afterSending(.loginUnconfirmed))
        }
        XCTAssertEqual(calls(), (1..<first).flatMap { _ in ["--help", "auth status", "-p"] } + ["--help", "auth status"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "a condensing call ran")
    }

    func testALaterCheckThatFailsStopsALongSummaryWithNothingSaved() async throws {
        // Only an unclear answer uses an attempt for the part already sent.
        let cases: [(String, Int32, ClaudeSummarizerError, Int)] = [(#"{"loggedIn": true}"#, 0, .loginUnconfirmed, 1),
                                                                    (#"{"loggedIn": false}"#, 1, .notLoggedIn, 0)]
        for (output, status, expected, attempts) in cases {
            clearCalls()
            try setOAuthAccount(true)
            try answer("auth-2", output, status: status)
            let library = MeetingLibrary(saver: FakeSaver())
            let environment = RealClaudeEnvironment(inParts())
            let scheduler = SummaryScheduler(library: library)
            scheduler.environment = environment
            let long = meeting(lines: 6)
            library.add([long])
            scheduler.summarize(long.id, force: true)
            let ended = await until(timeout: 60) { library.meeting(long.id)?.summaryPending != nil && library.phases[long.id]?.isSummarizing != true }
            XCTAssertTrue(ended, "\(expected)")
            XCTAssertEqual(calls(), ["--help", "auth status", "-p", "--help", "auth status"], "\(expected)")
            XCTAssertNil(library.meeting(long.id)?.summary, "\(expected)")
            XCTAssertEqual(library.meeting(long.id)?.summaryError, expected.localizedDescription)
            XCTAssertEqual(library.meeting(long.id)?.summaryPending?.attempts, attempts, "\(expected)")
            // Part 1 was sent, so the message can't say that nothing was.
            let message = try XCTUnwrap(library.meeting(long.id)?.summaryError)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("nothing was sent"), message)
            if expected == .loginUnconfirmed { XCTAssertEqual(message, Self.unconfirmed) }
        }
    }

    // MARK: Retries

    /// Hands a long meeting to a scheduler whose summaries all use the same `claude` value.
    private func scheduling(_ meeting: Meeting, _ claude: ClaudeSummarizer) -> (library: MeetingLibrary, scheduler: SummaryScheduler, environment: RealClaudeEnvironment) {
        let library = MeetingLibrary(saver: FakeSaver())
        let environment = RealClaudeEnvironment(claude)
        let scheduler = SummaryScheduler(library: library)
        scheduler.environment = environment
        library.add([meeting])
        return (library, scheduler, environment)
    }

    /// One run, from its first check to its end; nothing is run when `start` starts nothing.
    private func oneRun(_ library: MeetingLibrary, _ id: UUID, start: () -> Void) async -> Meeting? {
        clearCalls()
        start()
        let ended = await until(timeout: 60) { library.phases[id]?.isSummarizing != true }
        XCTAssertTrue(ended)
        return library.meeting(id)
    }

    /// `name`.sh first swaps the fake for a file that can't be started, so the next command can't be.
    private func breakTheCLI(after name: String, _ answer: String) throws {
        try Data([0xCA, 0xFE, 0x00, 0x01]).write(to: folder.appendingPathComponent("broken"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("broken").path)
        try run(name, "mv \"$dir/broken\" \"$0\"; echo '\(answer)'")
    }

    private func sent() -> Int { calls().filter { $0 == "-p" }.count }

    func testAFailureBeforeAnythingIsSentUsesNoAttempt() async throws {
        let script = try Data(contentsOf: fake)
        let cases: [(String, String, () throws -> Void)] = [
            ("an unclear check", Self.unconfirmed, { try self.answer("auth-1", "garbage") }),
            ("help can't start", Self.couldNotStart, { try Data([0xCA, 0xFE, 0x00, 0x01]).write(to: self.fake) }),
            ("auth status can't start", Self.couldNotStart, { try self.breakTheCLI(after: "help", "Commands:\n  auth   Manage authentication") }),
            ("-p can't start", Self.couldNotStart, { try self.breakTheCLI(after: "auth-1", FakeClaudeLogin.status) }),
        ]
        for (name, message, fail) in cases {
            try fail()
            var long = meeting(lines: 6)
            long.summaryPending = SummaryPending(reason: "x", attempts: 2, nextAttempt: .distantPast)
            let (library, scheduler, environment) = scheduling(long, inParts())
            let failed = await oneRun(library, long.id) { scheduler.retryPendingIfDue(now: Date()) }
            XCTAssertEqual(sent(), 0, name)
            XCTAssertEqual(failed?.summaryPending?.attempts, 2, name)
            XCTAssertEqual(failed?.summaryPending?.waits, 1, name)
            XCTAssertEqual(failed?.summaryError, message, name)
            withExtendedLifetime(environment) {}
            try script.write(to: fake)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            try answer("help", FakeClaudeLogin.help)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("auth-1.sh"))
        }
    }

    // MARK: The call's own first event

    /// `first` is the `-p` call's first stdout line; the answer comes only 3 s later and leaves a mark when printed.
    private func firstEvent(_ first: String?) throws {
        try run("init", first.map { "printf '%s\\n' '\($0)'" } ?? ":")
        try run("p", """
        sleep 3
        touch "$dir/printed-result"
        echo '{"type":"result","is_error":false,"result":"Plain words, not JSON notes."}'
        """)
    }

    private var printedResult: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("printed-result").path) }

    func testTheSubscriptionLoginInTheFirstEventLetsTheCallRun() async throws {
        try firstEvent(FakeClaudeLogin.initLine)
        clearCalls()
        let error = await send(.followUp, claude())
        XCTAssertNil(error)
        XCTAssertEqual(calls(), ["--help", "auth status", "-p"])
        XCTAssertTrue(printedResult)
        try answer("p", #"{"type":"assistant","message":{}}"# + "\n" + #"{"type":"result","is_error":false,"result":"","structured_output":{"tldr":"Done.","people":[],"decisions":[],"action_items":[]}}"#)
        let summary = try await claude().summarize(meeting())
        XCTAssertTrue(summary.markdown.contains("Done."), summary.markdown)
    }

    func testAnotherCredentialInTheFirstEventStopsTheCallBeforeItsAnswer() async throws {
        let firsts: [(String, String?)] = [
            ("API key", #"{"type":"system","subtype":"init","apiKeySource":"ANTHROPIC_API_KEY","model":"haiku"}"#),
            ("key helper", #"{"type":"system","subtype":"init","apiKeySource":"apiKeyHelper"}"#),
            ("managed key", #"{"type":"system","subtype":"init","apiKeySource":"/login managed key"}"#),
            ("not a string", #"{"type":"system","subtype":"init","apiKeySource":null}"#),
            ("no source", #"{"type":"system","subtype":"init","model":"haiku"}"#),
            ("not init", #"{"type":"assistant","apiKeySource":"none"}"#),
            ("garbage", "Claude Code 9.9.9 {apiKeySource: none}"),
        ]
        for (name, first) in firsts {
            try firstEvent(first)
            for request in Request.allCases {
                clearCalls()
                try? FileManager.default.removeItem(at: folder.appendingPathComponent("printed-result"))
                let started = Date()
                let error = await send(request, claude())
                XCTAssertEqual(error as? ClaudeSummarizerError, .loginUnconfirmed, "\(name), \(request)")
                XCTAssertEqual(error?.localizedDescription, Self.unconfirmed, name)
                XCTAssertEqual(calls(), ["--help", "auth status", "-p"], name)
                XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "\(name): stopped, not waited for")
                XCTAssertFalse(printedResult, "\(name): killed before it printed a result")
            }
        }
    }

    func testAnEndWithoutAFirstLineIsStoppedToo() async throws {
        // Exits at once with a result but no init line first: nothing of it is read.
        try run("init", ":")
        try answer("p", #"{"type":"result","is_error":false,"result":"Plain words."}"#)
        let error = await send(.followUp, claude())
        XCTAssertEqual(error as? ClaudeSummarizerError, .loginUnconfirmed)
    }

    func testAGoodFirstEventWithoutAResultIsAnOrdinaryFailure() async throws {
        try firstEvent(FakeClaudeLogin.initLine)
        try run("p", #"echo '{"type":"assistant","message":{}}'"#)
        let error = await send(.followUp, claude())
        XCTAssertEqual(error as? ClaudeSummarizerError, .failed("the reply could not be read"))
        try run("p", #"echo '{"type":"result","is_error":false,"result":"One."}'; echo '{"type":"result","is_error":false,"result":"Two."}'"#)
        let twice = await send(.followUp, claude())
        XCTAssertEqual(twice as? ClaudeSummarizerError, .failed("the reply could not be read"))
    }

    func testALineSeparatorInsideTheReplyStaysOneEvent() async throws {
        try firstEvent(FakeClaudeLogin.initLine)
        try run("p", "printf '%s\\n' '{\"type\":\"result\",\"is_error\":false,\"result\":\"First\u{2028}second\u{2029}third\u{85}end\"}'")
        clearCalls()
        let error = await send(.followUp, claude())
        XCTAssertNil(error)
        XCTAssertEqual(ClaudeInitCheck.resultEvent(in: FakeClaudeLogin.initLine + "\r\n" + #"{"type":"result","result":"a\#u{2028}b"}"# + "\r\n"),
                       #"{"type":"result","result":"a\#u{2028}b"}"#)
        let reply = try await claude().draftFollowUp(meeting())
        XCTAssertEqual(reply, "First\u{2028}second\u{2029}third\u{85}end")
    }

    func testACLIThatPrintsOnlyToStderrKeepsItsOwnError() async throws {
        try run("init", ":")
        try run("p", "echo 'Not logged in · Please run /login' >&2; exit 1")
        let loggedOut = await send(.followUp, claude())
        XCTAssertEqual(loggedOut as? ClaudeSummarizerError, .notLoggedIn)
        try run("p", "echo \"error: unknown option '--safe-mode'\" >&2; exit 1")
        let old = await send(.followUp, claude())
        guard case .outdated = old as? ClaudeSummarizerError else { return XCTFail("\(String(describing: old))") }
        try run("p", "echo 'node: crashed at start' >&2; exit 3")
        let crashed = await send(.summary, claude())
        XCTAssertEqual(crashed as? ClaudeSummarizerError, .failed("node: crashed at start"))
    }

    func testAStoppedFirstEventUsesNoAttempt() async throws {
        try firstEvent(#"{"type":"system","subtype":"init","apiKeySource":"ANTHROPIC_API_KEY"}"#)
        var long = meeting(lines: 6)
        long.summaryPending = SummaryPending(reason: "x", attempts: 2, nextAttempt: .distantPast)
        let (library, scheduler, environment) = scheduling(long, inParts())
        let failed = await oneRun(library, long.id) { scheduler.retryPendingIfDue(now: Date()) }
        XCTAssertEqual(failed?.summaryPending?.attempts, 2)
        XCTAssertEqual(failed?.summaryPending?.waits, 1)
        XCTAssertEqual(failed?.summaryError, Self.unconfirmed)
        XCTAssertNil(failed?.summary)
        XCTAssertFalse(printedResult)
        withExtendedLifetime(environment) {}
    }

    func testTheFirstEventIsReadForItsSourceOnly() {
        func refusal(_ line: String) -> ClaudeInitCheck.Reason? { ClaudeInitCheck.refusal(firstLine: Data(line.utf8)) }
        XCTAssertNil(refusal(FakeClaudeLogin.initLine))
        XCTAssertEqual(refusal(#"{"type":"system","subtype":"init","apiKeySource":"ANTHROPIC_API_KEY"}"#), .keySource)
        XCTAssertEqual(refusal(#"{"type":"system","subtype":"init","apiKeySource":"None"}"#), .keySource)
        XCTAssertEqual(refusal(#"{"type":"system","subtype":"init"}"#), .noKeySource)
        XCTAssertEqual(refusal(#"{"type":"system","subtype":"compact","apiKeySource":"none"}"#), .notInit)
        XCTAssertEqual(refusal(""), .notInit)
        XCTAssertEqual(ClaudeInitCheck.resultEvent(in: FakeClaudeLogin.initLine + "\n" + #"{"type":"result","result":"x"}"# + "\n"), #"{"type":"result","result":"x"}"#)
        XCTAssertEqual(ClaudeInitCheck.resultEvent(in: FakeClaudeLogin.initLine + "\n"), "")
    }

    func testAFailureAfterSomethingIsSentUsesOneAttempt() async throws {
        let script = try Data(contentsOf: fake), reply = try Data(contentsOf: folder.appendingPathComponent("p.sh"))
        // A whole summary first, to find the call that combines the parts: the only one with this schema.
        try StructuredSummary.notesSchemaJSON.write(to: folder.appendingPathComponent("final-schema.txt"), atomically: true, encoding: .utf8)
        try run("p", """
        for arg in "$@"; do if [ "$arg" = "$(cat "$dir/final-schema.txt")" ]; then echo "$number" >> "$dir/final.txt"; fi; done
        echo '{"type":"result","is_error":false,"result":"Plain words, not JSON notes."}'
        """)
        var claude = inParts()
        claude.singleCallCharacters = 300
        _ = try await claude.summarize(meeting(lines: 6))
        let combining = try String(contentsOf: folder.appendingPathComponent("final.txt"), encoding: .utf8).split(separator: "\n").compactMap { Int($0) }
        XCTAssertEqual(combining.count, 1)
        let final = try XCTUnwrap(combining.first)
        XCTAssertGreaterThan(final, 4, "after at least two parts, each asked twice")

        let cases: [(String, Int, String, () throws -> Void)] = [
            ("between parts", 1, Self.unconfirmed, { try self.answer("auth-2", "garbage") }),
            ("before the combining call", final - 1, Self.unconfirmed, { try self.answer("auth-\(final)", "garbage") }),
            ("help can't start", 1, Self.couldNotStart, { try self.breakTheCLI(after: "p", #"{"type":"result","is_error":false,"result":"Plain words."}"#) }),
            ("-p can't start", 1, Self.couldNotStart, { try self.breakTheCLI(after: "auth-2", FakeClaudeLogin.status) }),
        ]
        for (name, count, message, fail) in cases {
            try reply.write(to: folder.appendingPathComponent("p.sh"))
            try fail()
            let long = meeting(lines: 6)
            let (library, scheduler, environment) = scheduling(long, claude)
            let failed = await oneRun(library, long.id) { scheduler.summarize(long.id) }
            XCTAssertEqual(sent(), count, name)
            XCTAssertEqual(failed?.summaryPending?.attempts, 1, name)
            XCTAssertNil(failed?.summaryPending?.waits, name)
            XCTAssertEqual(failed?.summaryError, message, name)
            XCTAssertNil(failed?.summary, name)
            withExtendedLifetime(environment) {}
            try script.write(to: fake)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            for file in ["auth-2.sh", "auth-\(final).sh"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(file)) }
        }
    }

    func testThreeFailuresAfterSendingEndTheRetriesAndAUserRetryStartsAfresh() async throws {
        try answer("auth-2", "garbage")
        let long = meeting(lines: 6)
        let (library, scheduler, environment) = scheduling(long, inParts())
        for (attempt, wait) in [(1, 300.0), (2, 900.0), (3, 0.0)] {
            let failed = await oneRun(library, long.id) {
                if attempt == 1 { scheduler.summarize(long.id) } else { scheduler.retryPendingIfDue(now: Date().addingTimeInterval(Double(attempt) * 3_600)) }
            }
            XCTAssertEqual(sent(), 1)
            XCTAssertEqual(failed?.summaryPending?.attempts, attempt)
            let next = failed?.summaryPending?.nextAttempt.timeIntervalSinceNow ?? -1_000
            XCTAssertTrue((wait - 20...wait).contains(next), "attempt \(attempt): \(next)")
        }
        XCTAssertEqual(library.meeting(long.id)?.summaryPending?.isExhausted, true)
        _ = await oneRun(library, long.id) { scheduler.retryPendingIfDue(now: Date().addingTimeInterval(30 * 86_400)) }
        XCTAssertEqual(calls(), [], "no fourth automatic run")

        // The user's own retry counts from the start, both after sending and before.
        var retried = await oneRun(library, long.id) { scheduler.summarize(long.id, force: true) }
        XCTAssertEqual(sent(), 1)
        XCTAssertEqual(retried?.summaryPending?.attempts, 1)
        try answer("auth-1", "garbage")
        retried = await oneRun(library, long.id) { scheduler.summarize(long.id, force: true) }
        XCTAssertEqual(sent(), 0)
        XCTAssertEqual(retried?.summaryPending?.attempts, 0)
        withExtendedLifetime(environment) {}
    }

    func testAttemptsAfterSendingSurviveARestart() async throws {
        try answer("auth-2", "garbage")
        var saved = meeting(lines: 6)
        for attempt in 1...4 {
            let (library, scheduler, environment) = scheduling(saved, inParts())
            let failed = await oneRun(library, saved.id) {
                if attempt == 1 { scheduler.summarize(saved.id) } else { scheduler.retryPendingIfDue(now: Date()) }
            }
            XCTAssertEqual(sent(), attempt < 4 ? 1 : 0, "launch \(attempt)")
            XCTAssertEqual(failed?.summaryPending?.attempts, min(attempt, 3))
            withExtendedLifetime(environment) {}
            // As the next launch reads it from meeting.json.
            saved = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(XCTUnwrap(failed)))
        }
    }

    /// Each run starts with nothing sent, and a failure before sending neither uses an attempt nor gives any back.
    func testFailuresBeforeAndAfterSendingAddUpCorrectly() async throws {
        let long = meeting(lines: 6)
        let (library, scheduler, environment) = scheduling(long, inParts())
        let runs: [(afterSending: Bool, attempts: Int)] = [(false, 0), (true, 1), (false, 1), (false, 1), (true, 2), (false, 2), (true, 3)]
        for (index, expected) in runs.enumerated() {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("auth-1.sh"))
            try answer(expected.afterSending ? "auth-2" : "auth-1", "garbage")
            let failed = await oneRun(library, long.id) {
                if index == 0 { scheduler.summarize(long.id) } else { scheduler.retryPendingIfDue(now: Date().addingTimeInterval(Double(index) * 7_200)) }
            }
            XCTAssertEqual(sent(), expected.afterSending ? 1 : 0, "run \(index)")
            XCTAssertEqual(failed?.summaryPending?.attempts, expected.attempts, "run \(index)")
        }
        XCTAssertEqual(library.meeting(long.id)?.summaryPending?.isExhausted, true)
        withExtendedLifetime(environment) {}
    }

    func testAUsageLimitAfterSomePartsStillUsesNoAttempt() async throws {
        try run("p", """
        if [ "$number" = 3 ]; then echo '{"type":"result","is_error":true,"result":"Claude usage limit reached."}'; exit 1; fi
        echo '{"type":"result","is_error":false,"result":"Plain words, not JSON notes."}'
        """)
        let long = meeting(lines: 6)
        let (library, scheduler, environment) = scheduling(long, inParts())
        for wait in 1...4 {
            let failed = await oneRun(library, long.id) {
                if wait == 1 { scheduler.summarize(long.id) } else { scheduler.retryPendingIfDue(now: Date().addingTimeInterval(Double(wait) * 7_200)) }
            }
            XCTAssertEqual(sent(), 3)
            XCTAssertEqual(failed?.summaryPending?.attempts, 0)
            XCTAssertEqual(failed?.summaryPending?.waits, wait)
            XCTAssertEqual(failed?.summaryError, "Claude Code hit its usage limit: Claude usage limit reached.")
        }
        withExtendedLifetime(environment) {}
    }

    func testTurningSummariesOffPartwayUsesNoAttempt() async throws {
        let off = folder.appendingPathComponent("off")
        // Off wins over the unclear second check, though a part was sent.
        try run("auth-2", "touch \"$dir/off\"; echo garbage")
        var claude = inParts()
        claude.isEnabled = { !FileManager.default.fileExists(atPath: off.path) }
        var long = meeting(lines: 6)
        let pending = SummaryPending(reason: "x", attempts: 1, nextAttempt: .distantPast)
        long.summaryPending = pending
        let (library, scheduler, environment) = scheduling(long, claude)
        let stopped = await oneRun(library, long.id) { scheduler.retryPendingIfDue(now: Date()) }
        XCTAssertEqual(calls(), ["--help", "auth status", "-p", "--help", "auth status"])
        XCTAssertEqual(stopped?.summaryPending, pending)
        XCTAssertNil(stopped?.summaryError)
        withExtendedLifetime(environment) {}
    }

    /// `#!/usr/bin/env node` without `node`: the file starts, but Claude can't.
    func testAMissingInterpreterMeansClaudeCannotStart() async throws {
        try "#!/usr/bin/env chrupio-test-no-such-program\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        for request in Request.allCases {
            let error = await send(request, claude())
            XCTAssertEqual(error?.localizedDescription, Self.couldNotStart, "\(request)")
        }
    }

    func testAFailedCallIsNeverSaidNotToHaveStarted() async throws {
        try run("p", "echo 'env: node: No such file or directory' >&2; exit 127")
        for request in Request.allCases {
            let error = await send(request, claude())
            XCTAssertEqual(error as? ClaudeSummarizerError, .failed("env: node: No such file or directory"), "\(request)")
        }
    }

    // MARK: Order

    func testTurningSummariesOffDuringTheCheckSendsNothing() async throws {
        let off = folder.appendingPathComponent("off")
        // Off wins over the check's answer, whatever it is.
        for output in [FakeClaudeLogin.status, "garbage", #"{"loggedIn": true, "authMethod": "api_key"}"#] {
            try run("auth", "touch \"$dir/off\"; echo '\(output)'")
            for request in Request.allCases {
                try? FileManager.default.removeItem(at: off)
                clearCalls()
                var claude = claude()
                claude.isEnabled = { !FileManager.default.fileExists(atPath: off.path) }
                let error = await send(request, claude)
                XCTAssertTrue(error is ClaudeSummariesOff, "\(request), \(output): \(String(describing: error))")
                XCTAssertEqual(calls(), ["--help", "auth status"], "\(request), \(output)")
            }
        }
    }

    func testTheOtherChecksStillComeBeforeTheLoginCheck() async throws {
        try answer("auth", "garbage")
        var off = claude()
        off.isEnabled = { false }
        for request in Request.allCases {
            let error = await send(request, off)
            XCTAssertTrue(error is ClaudeSummariesOff)
        }
        do {
            _ = try await claude().summarize(Meeting(title: "Empty", platform: .meet))
            XCTFail("expected an error")
        } catch SummarizerError.emptyTranscript {}
        var missing = claude()
        missing.executable = folder.appendingPathComponent("nothing")
        for request in Request.allCases {
            let error = await send(request, missing)
            XCTAssertEqual(error as? ClaudeSummarizerError, .notInstalled)
        }
        XCTAssertEqual(calls(), [])
    }

    // MARK: The error

    /// The reason is logged. It is one of a fixed list, so it can't hold anything the CLI printed.
    func testAnUnclearCheckHasAFixedReason() async {
        func result(_ status: Int32, _ stdout: String, _ stderr: String = "", timedOut: Bool = false, signal: Bool = false) -> ProcessResult {
            ProcessResult(status: status, timedOut: timedOut, stdout: stdout, stderr: stderr, killedBySignal: signal)
        }
        let good = result(0, FakeClaudeLogin.help)
        let cases: [(ProcessResult?, ProcessResult?, ClaudeLoginCheck.Reason)] = [
            (result(0, FakeClaudeLogin.help, timedOut: true), nil, .helpTimedOut),
            (result(1, FakeClaudeLogin.help, signal: true), nil, .helpSignal),
            (result(1, FakeClaudeLogin.help), nil, .helpFailed),
            (result(0, "someone@example.com"), nil, .helpUnreadable),
            (good, result(0, FakeClaudeLogin.status, timedOut: true), .statusTimedOut),
            (good, result(1, "", "Not logged in", signal: true), .statusSignal),
            (good, result(0, "someone@example.com"), .statusUnreadable),
            (good, result(0, #"{"loggedIn": "#), .statusUnreadable),
            (good, result(1, FakeClaudeLogin.status), .statusExit),
            (good, result(0, FakeClaudeLogin.status, "Not logged in"), .statusStderr),
            (good, result(0, FakeClaudeLogin.status, "\0"), .statusStderr),
            (good, result(0, #"{"loggedIn": true}"#), .statusNoMethod),
        ]
        for (help, status, reason) in cases {
            let verdict = await ClaudeLoginCheck.verdict { $0 == ["--help"] ? help : status }
            XCTAssertEqual(verdict, .unclear(reason))
        }
    }

    func testOnlyAMissingInterpreterCountsAsNotStarted() async {
        func result(_ status: Int32, _ stdout: String, _ stderr: String, timedOut: Bool = false, signal: Bool = false) -> ProcessResult {
            ProcessResult(status: status, timedOut: timedOut, stdout: stdout, stderr: stderr, killedBySignal: signal)
        }
        let good = result(0, FakeClaudeLogin.help, ""), line = "env: node: No such file or directory\n"
        for missing in [nil, result(127, "", line)] {
            let help = await ClaudeLoginCheck.verdict { _ in missing }
            XCTAssertEqual(help, .notStarted(.helpNotStarted))
            let status = await ClaudeLoginCheck.verdict { $0 == ["--help"] ? good : missing }
            XCTAssertEqual(status, .notStarted(.statusNotStarted))
        }
        // Claude, or a script around it, may have run.
        let others = [result(1, "", line), result(126, "", line), result(127, "Loading", line), result(127, "", "Loading\n" + line),
                      result(127, "", line + "Error\n"), result(127, "", "sh: node: command not found\n"), result(127, "", ""),
                      result(127, "", line, timedOut: true), result(127, "", line, signal: true)]
        for (index, other) in others.enumerated() {
            let help = await ClaudeLoginCheck.verdict { _ in other }
            let status = await ClaudeLoginCheck.verdict { $0 == ["--help"] ? good : other }
            for verdict in [help, status] {
                guard case .unclear = verdict else { XCTFail("\(index): \(verdict)"); continue }
            }
        }
    }

    func testAnUnconfirmedLoginIsWaitedOutAndRecognised() {
        let error = ClaudeSummarizerError.loginUnconfirmed
        XCTAssertEqual(error.localizedDescription, Self.unconfirmed)
        XCTAssertEqual(error.reason, "login not confirmed")
        XCTAssertNil(error.detail)
        XCTAssertTrue(SummaryPending.isRetryable(error))
        XCTAssertFalse(SummaryPending.countsTowardMaximum(error))
        XCTAssertTrue(SummaryPending.stopsBatch(error))
        XCTAssertTrue(ClaudeSummarizerError.isSummaryFailure(Self.unconfirmed))
    }

    /// Something sent changes whether the failure counts, and nothing else. The batch stops as it did before the two
    /// start failures shared a message: for one the check finds, not for one of the call itself.
    func testSomethingSentChangesOnlyWhetherTheFailureCounts() {
        let cases: [(ClaudeSummarizerError, String, Bool)] = [(.loginUnconfirmed, Self.unconfirmed, true), (.checkNotStarted, Self.couldNotStart, true),
                                                              (.launchFailed("x"), Self.couldNotStart, false)]
        for (error, message, stopsBatch) in cases {
            XCTAssertFalse(SummaryPending.countsTowardMaximum(error), "\(error)")
            XCTAssertTrue(SummaryPending.countsTowardMaximum(ClaudeSummarizerError.afterSending(error)), "\(error)")
            for either in [error, .afterSending(error)] {
                XCTAssertEqual(either.localizedDescription, message, "\(either)")
                XCTAssertEqual(either.reason, error.reason, "\(either)")
                XCTAssertEqual(either.detail, error.detail, "\(either)")
                XCTAssertTrue(SummaryPending.isRetryable(either), "\(either)")
                XCTAssertEqual(SummaryPending.stopsBatch(either), stopsBatch, "\(either)")
            }
        }
    }

    /// Only the message was saved, and this library and scheduler have never seen the failure.
    func testAFailureSavedOnlyAsAMessageIsClearedByALaterSummary() async {
        for message in [Self.unconfirmed, Self.couldNotStart, "Claude Code could not be started: The file doesn't exist.", "Claude Code is not logged in. Run claude and /login."] {
            let cleared = await errorAfterASummary(of: message)
            XCTAssertNil(cleared, message)
        }
        let warning = "Part of the audio couldn't be transcribed."
        let kept = await errorAfterASummary(of: warning)
        XCTAssertEqual(kept, warning)
    }

    private func errorAfterASummary(of message: String) async -> String? {
        let library = MeetingLibrary(saver: FakeSaver())
        let environment = FakeSummaryEnvironment()
        let scheduler = SummaryScheduler(library: library)
        scheduler.environment = environment
        var saved = meeting(lines: 5)
        saved.error = message
        library.add([saved])
        scheduler.summarize(saved.id)
        let done = await until { library.meeting(saved.id)?.summary != nil && library.phases[saved.id]?.isSummarizing != true }
        XCTAssertTrue(done, message)
        return library.meeting(saved.id)?.error
    }

    func testAnUnconfirmedLoginStopsTheBatchAndALaterSuccessClearsIt() async {
        let library = MeetingLibrary(saver: FakeSaver())
        let environment = FakeSummaryEnvironment()
        let notifier = FakeNotifier()
        let scheduler = SummaryScheduler(library: library)
        scheduler.environment = environment
        scheduler.notifier = notifier
        var first = meeting(lines: 5), second = meeting(lines: 5)
        first.summaryPending = SummaryPending(reason: "x", attempts: 2, nextAttempt: Date().addingTimeInterval(-600))
        second.summaryPending = SummaryPending(reason: "x", attempts: 2, nextAttempt: Date().addingTimeInterval(-60))
        library.add([first, second])
        environment.summarizer.script(.failure(ClaudeSummarizerError.loginUnconfirmed))
        scheduler.retryPendingIfDue(now: Date())
        let failed = await until { library.meeting(first.id)?.summaryError != nil && library.phases[first.id]?.isSummarizing != true }
        XCTAssertTrue(failed)
        await settle()
        XCTAssertEqual(environment.summarizer.callCount, 1, "the next meeting would get the same answer")
        XCTAssertEqual(library.meeting(first.id)?.summaryPending?.attempts, 2)
        XCTAssertEqual(library.meeting(first.id)?.summaryPending?.waits, 1)
        XCTAssertEqual(library.meeting(second.id)?.summaryPending?.attempts, 2)

        scheduler.summarize(first.id, force: true)
        let done = await until { library.meeting(first.id)?.summary != nil && library.phases[first.id]?.isSummarizing != true }
        XCTAssertTrue(done)
        XCTAssertNil(library.meeting(first.id)?.error)
    }
}

/// Hands the scheduler a real `ClaudeSummarizer` (with a fake `claude`).
@MainActor
private final class RealClaudeEnvironment: SummarySchedulerEnvironment {
    let claude: ClaudeSummarizer
    let isRecording = false
    let claudeEnabled = true

    init(_ claude: ClaudeSummarizer) { self.claude = claude }

    func isTranscriptOpen(_ id: UUID) -> Bool { false }
    func isBusy(_ id: UUID) -> Bool { false }
    func expectedAttendees(for title: String) -> [String]? { nil }
    func makeSummarizer(for meeting: Meeting) -> MeetingSummarizing { claude }
    func activityChanged() {}
}
