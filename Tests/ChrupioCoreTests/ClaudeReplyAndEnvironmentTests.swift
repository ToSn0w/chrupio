import Foundation
@testable import ChrupioCore
import XCTest

/// A reply with a malformed field, errors read only from what the CLI said, the variables passed on to claude,
/// finding claude behind an alias, and token estimates for scripts outside ASCII.
final class ClaudeReplyAndEnvironmentTests: XCTestCase {
    func testOneMalformedFieldDoesNotCostTheReply() throws {
        let stdout = """
        {"type":"result","subtype":"success","is_error":false,"result":"","duration_ms":"fast","structured_output":{
          "tldr":"Short.",
          "people":[{"name":"Anna","status":["Report",7],"blockers":"none","next_steps":[]},{"status":["no name"]},"oops"],
          "decisions":["Ship Friday",{"text":"not a string"}],
          "action_items":[{"action":"Send the deck","owner":"Anna","confidence":"high","tickets":[1,"PRJ-1"],"deadline":5},
                          {"owner":"Tom"},
                          {"task":"Check prod","owner":null}],
          "title":12,
          "headings":{"summary":"Zusammenfassung","tasks":3}}}
        """
        let notes = try ClaudeSummarizer.parse(stdout: stdout, stderr: "", status: 0)
        XCTAssertEqual(notes.tldr, "Short.")
        XCTAssertEqual(notes.people, [ClaudeNotes.Person(name: "Anna", status: ["Report"])])
        XCTAssertEqual(notes.decisions, ["Ship Friday"])
        XCTAssertEqual(notes.actionItems.map(\.task), ["Send the deck", "Check prod"])
        XCTAssertEqual(notes.actionItems[0].tickets, ["PRJ-1"])
        XCTAssertNil(notes.actionItems[0].confidence)
        XCTAssertNil(notes.actionItems[0].due)
        XCTAssertEqual(notes.actionItems[1].owner, "Unassigned")
        XCTAssertNil(notes.title)
        XCTAssertEqual(notes.headings, ["summary": "Zusammenfassung"])
        XCTAssertEqual(notes.dropped, 4, "two people, a decision and an action item were left out")

        // A field of the wrong kind is read as missing, not as a failure.
        let odd = try ClaudeSummarizer.parse(stdout: #"{"is_error":false,"structured_output":{"tldr":"Short.","people":"nobody","decisions":null}}"#, stderr: "", status: 0)
        XCTAssertEqual(odd.tldr, "Short.")
        XCTAssertTrue(odd.people.isEmpty && odd.decisions.isEmpty && odd.actionItems.isEmpty)
        XCTAssertEqual(try ClaudeSummarizer.reply(stdout: #"{"is_error":false,"structured_output":"text","result":"Hello"}"#, stderr: "", status: 0), "Hello")
    }

    func testErrorsAreReadOnlyFromTheResultFieldAndStderr() {
        func error(_ stdout: String, stderr: String = "", status: Int32 = 1) -> ClaudeSummarizerError? {
            do { _ = try ClaudeSummarizer.parse(stdout: stdout, stderr: stderr, status: status); return nil } catch { return error as? ClaudeSummarizerError }
        }
        // The reply holds the meeting's own words; a killed or cut-off call must not be read as a login problem.
        let cut = #"{"type":"result","is_error":false,"structured_output":{"tldr":"Users who are not logged in land on /login and hit your usage limit"#
        XCTAssertEqual(error(cut), .failed("exit status 1"))
        XCTAssertEqual(error(cut, status: 0), .failed("the reply could not be read"))
        let whole = #"{"type":"result","is_error":false,"result":"The /login page is broken","structured_output":{"tldr":"Fix /login."}}"#
        XCTAssertEqual(error(whole, status: 3), .failed("exit status 3"), "a reply's text is not the CLI's error")
        XCTAssertEqual(error(cut, stderr: "Error: socket hang up"), .failed("Error: socket hang up"))

        // What the CLI itself says still decides.
        XCTAssertEqual(error(#"{"is_error":true,"result":"Invalid API key · Please run /login"}"#), .notLoggedIn)
        XCTAssertEqual(error("", stderr: "Not logged in"), .notLoggedIn)
        XCTAssertEqual(error(#"{"is_error":true,"result":"Claude usage limit reached"}"#, status: 0), .usageLimit("Claude usage limit reached"))
        XCTAssertEqual(error("", stderr: "error: unknown option '--safe-mode'"), .outdated("error: unknown option '--safe-mode'"))
        XCTAssertEqual(error(#"{"is_error":true,"result":"Prompt is too long"}"#), .failed("Prompt is too long"))
        XCTAssertTrue(ClaudeSummarizerError.isPromptTooLong("Prompt is too long"))
        XCTAssertFalse(ClaudeSummarizerError.isPromptTooLong("API error 529 overloaded"))
    }

    func testAReplyWithOnlyDecisionsOrTasksIsNotes() throws {
        let tasks = #"{"is_error":false,"structured_output":{"tldr":"","people":[],"decisions":[],"action_items":[{"action":"Send the deck","owner":"Anna"}]}}"#
        XCTAssertEqual(try ClaudeSummarizer.parse(stdout: tasks, stderr: "", status: 0).actionItems.map(\.task), ["Send the deck"])
        let decisions = #"{"is_error":false,"structured_output":{"tldr":" ","people":[],"decisions":["Ship Friday"],"action_items":[]}}"#
        XCTAssertEqual(try ClaudeSummarizer.parse(stdout: decisions, stderr: "", status: 0).decisions, ["Ship Friday"])
        let nothing = #"{"is_error":false,"subtype":"success","structured_output":{"tldr":"","people":[],"decisions":[],"action_items":[]}}"#
        XCTAssertThrowsError(try ClaudeSummarizer.parse(stdout: nothing, stderr: "", status: 0)) {
            XCTAssertEqual($0 as? ClaudeSummarizerError, .failed("the reply had no notes (success)"))
        }
    }

    func testEmptyStructuredOutputFallsBackToTheTextReply() throws {
        let text = #"{\"tldr\":\"Short.\",\"people\":[],\"decisions\":[\"Ship Friday\"],\"action_items\":[]}"#
        for empty in ["{}", "[]", "null", #"{"tldr":"","people":[]}"#] {
            let stdout = #"{"is_error":false,"structured_output":"# + empty + #","result":""# + text + #""}"#
            let notes = try ClaudeSummarizer.parse(stdout: stdout, stderr: "", status: 0)
            XCTAssertEqual(notes.tldr, "Short.", empty)
            XCTAssertEqual(notes.decisions, ["Ship Friday"], empty)
        }
        for empty in ["{}", "[]", "null"] {
            let stdout = #"{"is_error":false,"structured_output":"# + empty + #","result":"Hello"}"#
            XCTAssertEqual(try ClaudeSummarizer.reply(stdout: stdout, stderr: "", status: 0), "Hello", empty)
        }
        XCTAssertEqual(try ClaudeSummarizer.reply(stdout: #"{"is_error":false,"structured_output":{"a":1},"result":"Hello"}"#, stderr: "", status: 0), #"{"a":1}"#)
        XCTAssertThrowsError(try ClaudeSummarizer.reply(stdout: #"{"is_error":false,"structured_output":{},"result":" "}"#, stderr: "", status: 0))
    }

    func testAListLostToMalformedItemsIsRemembered() throws {
        let stdout = """
        {"is_error":false,"structured_output":{"tldr":"Short.","people":[{"status":["no name"]},"oops"],
          "decisions":["Ship Friday",{"text":"not a string"}],"action_items":[{"owner":"Tom"}]}}
        """
        let notes = try ClaudeSummarizer.parse(stdout: stdout, stderr: "", status: 0)
        XCTAssertEqual(notes.lostLists, ["people", "action items"], "decisions kept one item")
        XCTAssertEqual(notes.lostListWarnings.count, 2)
        XCTAssertTrue(notes.lostListWarnings[0].contains("people that couldn't be read"))
        let fine = try ClaudeSummarizer.parse(stdout: #"{"is_error":false,"structured_output":{"tldr":"Short.","people":[],"decisions":[],"action_items":[]}}"#, stderr: "", status: 0)
        XCTAssertTrue(fine.lostListWarnings.isEmpty, "a list the model left empty is not a lost one")
    }

    func testCredentialsInWhatTheCLISaidAreNeverKept() {
        let redacted = ClaudeSummarizerError.redacted
        XCTAssertEqual(redacted("Invalid key sk-ant-api03-AbC_dEf-123456 given"), "Invalid key [redacted] given")
        XCTAssertEqual(redacted("401 for sk-proj1234567890"), "401 for [redacted]")
        XCTAssertEqual(redacted("Authorization: Bearer eyJhbGciOi.J9-abc_def/+= failed"), "Authorization: Bearer [redacted] failed")
        XCTAssertEqual(redacted("header x-api-key: abc123def rejected"), "header x-api-key: [redacted] rejected")
        XCTAssertEqual(redacted("GET https://api.example.com/v1?api_key=abc123&x=1 and token=xyz987; ANTHROPIC_API_KEY=\"quoted-secret\""),
                       "GET https://api.example.com/v1?api_key=[redacted]&x=1 and token=[redacted]; ANTHROPIC_API_KEY=\"[redacted]\"")
        XCTAssertEqual(redacted("proxy http://anna:hunter2@proxy.corp:8080 refused"), "proxy http://[redacted]@proxy.corp:8080 refused")
        XCTAssertEqual(redacted("Error: socket hang up at 10:15:22"), "Error: socket hang up at 10:15:22", "ordinary text is left alone")
        XCTAssertEqual(redacted("You've hit your session limit. Resets at 3pm."), "You've hit your session limit. Resets at 3pm.")

        // The error on the meeting is built from the redacted text, also when the secret sits past 300 characters' start.
        let stderr = "Error: request to https://user:pass@gateway.corp/v1 failed with key sk-ant-api03-SECRETSECRETSECRET " + String(repeating: "x", count: 400)
        XCTAssertThrowsError(try ClaudeSummarizer.parse(stdout: "", stderr: stderr, status: 1)) { error in
            let text = error.localizedDescription
            XCTAssertFalse(text.contains("SECRET") || text.contains("user:pass"), text)
            XCTAssertTrue(text.contains("https://[redacted]@gateway.corp/v1 failed with key [redacted]"), text)
            guard case .failed(let message)? = error as? ClaudeSummarizerError else { return XCTFail("\(error)") }
            XCTAssertEqual(message.count, 300)
        }
    }

    private func summarizer(home: String = "/Users/someone", configDir: String? = nil) -> ClaudeSummarizer {
        var claude = ClaudeSummarizer(executable: URL(fileURLWithPath: "/opt/homebrew/bin/claude"), configDir: configDir, home: home)
        claude.appEnvironment = [:]
        return claude
    }

    /// Every name that could move a summary from the Claude subscription to API credits or a cloud provider.
    static let billingVariables = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL", "ANTHROPIC_CUSTOM_HEADERS", "ANTHROPIC_VERTEX_PROJECT_ID",
        "ANTHROPIC_BEDROCK_BASE_URL", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_OAUTH_TOKEN",
        "AWS_PROFILE", "AWS_REGION", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_BEARER_TOKEN_BEDROCK",
        "GOOGLE_APPLICATION_CREDENTIALS", "CLOUD_ML_REGION",
    ]
    static let proxyVariables = ["HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy", "NODE_EXTRA_CA_CERTS"]

    func testOnlyProxySettingsReachClaudeNeverACredential() {
        var claude = summarizer()
        var app = Dictionary(uniqueKeysWithValues: (Self.billingVariables + Self.proxyVariables).map { ($0, "app-\($0)") })
        app.merge(["CLAUDECODE": "1", "CLAUDE_CODE_MESSAGING_TOKEN": "secret", "CLAUDE_CODE_ENTRYPOINT": "cli", "GITHUB_TOKEN": "gh",
                   "HOME": "/Users/app", "PATH": "/app/bin"]) { $1 }
        claude.appEnvironment = app
        var shell = Dictionary(uniqueKeysWithValues: (Self.billingVariables + Self.proxyVariables).map { ($0, "shell-\($0)") })
        shell.merge(["EDITOR": "vim", "PATH": "/shell"]) { $1 }

        for environment in [claude.environment, claude.environment(shell: shell)] {
            let environment = environment.compactMapValues { $0 }
            for name in Self.billingVariables { XCTAssertNil(environment[name], name) }
            XCTAssertFalse(environment.keys.contains { $0.hasPrefix("ANTHROPIC_") || $0.hasPrefix("AWS_") || $0.hasPrefix("CLAUDE_CODE_") || $0.hasPrefix("GOOGLE_") })
            XCTAssertFalse(environment.values.contains { $0.contains("ANTHROPIC") || $0.contains("AWS_") }, "no credential value under another name")
            for name in Self.proxyVariables { XCTAssertEqual(environment[name], "app-\(name)", "the app's own value wins") }
            XCTAssertEqual(Set(environment.keys), Set(Self.proxyVariables + ["HOME", "USER", "LOGNAME", "PATH", "LANG"]))
            XCTAssertEqual(environment["HOME"], "/Users/someone", "the call's own values are never replaced")
            XCTAssertTrue(environment["PATH"]?.hasPrefix("/opt/homebrew/bin:") == true)
        }

        // The login shell fills in the proxy an app opened from Finder lacks, and only that.
        claude.appEnvironment = ["ANTHROPIC_API_KEY": "sk-app"]
        let merged = claude.environment(shell: shell).compactMapValues { $0 }
        XCTAssertEqual(merged["HTTPS_PROXY"], "shell-HTTPS_PROXY")
        XCTAssertEqual(merged["https_proxy"], "shell-https_proxy")
        XCTAssertNil(merged["ANTHROPIC_API_KEY"])
        XCTAssertNil(merged["EDITOR"])

        for name in Self.billingVariables {
            XCTAssertTrue(ClaudeCLI.changesBilling(name), name)
            XCTAssertFalse(ClaudeCLI.isPassedThrough(name), name)
        }
        for name in Self.proxyVariables { XCTAssertFalse(ClaudeCLI.changesBilling(name), name) }
        XCTAssertTrue(ClaudeCLI.passedThroughNames.allSatisfy { !ClaudeCLI.changesBilling($0) })
    }

    func testNotLoggedInAsksForTheSubscriptionAndNoMessageOffersAnAPIKey() {
        let failures: [ClaudeSummarizerError] = [.notInstalled, .notLoggedIn, .loginUnconfirmed, .timedOut, .usageLimit(""), .checkNotStarted, .afterSending(.loginUnconfirmed), .launchFailed(""), .failed(""),
                                                 .modelUnavailable(""), .outdated("")]
        XCTAssertTrue(ClaudeSummarizerError.notLoggedIn.localizedDescription.contains("log in with your Claude subscription"))
        for failure in failures {
            XCTAssertNil((failure.localizedDescription + failure.reason).range(of: "api key|api credit|bedrock|vertex", options: [.regularExpression, .caseInsensitive]))
        }
        XCTAssertTrue(ClaudeSummarizerError.isSummaryFailure("Claude Code is not logged in. Run claude and /login."), "as saved before the wording changed")
        XCTAssertTrue(ClaudeSummarizerError.isSummaryFailure(ClaudeSummarizerError.notLoggedIn.localizedDescription))
    }

    func testShellEnvironmentOutputIsReadByNameAndTheShellPrintsOnlyProxyNames() {
        let output = "Welcome to zsh\nPATH=/usr/bin\nANTHROPIC_API_KEY=sk=with=equals\nAWS_PROFILE=work\nnot a variable\nHTTPS_PROXY=http://u:p@proxy:8080/?a=b\nNO_PROXY=\nTERM=xterm\n"
        XCTAssertEqual(ClaudeCLI.environment(fromShell: output), ["HTTPS_PROXY": "http://u:p@proxy:8080/?a=b"])
        XCTAssertFalse(ClaudeCLI.isPassedThrough("CLAUDE_CODE_USE_VERTEX"))
        XCTAssertFalse(ClaudeCLI.isPassedThrough("CLAUDE_CODE_OAUTH_TOKEN_FILE"))
        XCTAssertFalse(ClaudeCLI.isPassedThrough("CLAUDE_CONFIG_DIR"), "set from the app's own setting")
        // The shell is asked for the proxy names one by one, never for its whole environment.
        XCTAssertFalse(ClaudeCLI.environmentCommand.contains("env"))
        for name in Self.proxyVariables { XCTAssertTrue(ClaudeCLI.environmentCommand.contains(" \(name)"), name) }
        for name in Self.billingVariables { XCTAssertFalse(ClaudeCLI.environmentCommand.contains(name), name) }
    }

    func testAFailedShellReadIsAskedAgainAndAGoodOneIsKept() async {
        let reads = Counter()
        let clock = TestClock()
        let answers = LockedAnswers([nil, ["HTTPS_PROXY": "http://proxy"], ["HTTPS_PROXY": "http://other"]])
        let shell = LoginShellEnvironment(read: { reads.increment(); return answers.next() }, now: { clock.now })
        var values = await shell.values()
        XCTAssertEqual(values, [:], "a failed read gives nothing")
        values = await shell.values()
        XCTAssertEqual(values, ["HTTPS_PROXY": "http://proxy"], "and is not remembered: the next call asks again")
        clock.advance(590)
        values = await shell.values()
        XCTAssertEqual(values, ["HTTPS_PROXY": "http://proxy"])
        XCTAssertEqual(reads.value, 2, "a good answer is kept for 10 minutes")
        clock.advance(20)
        values = await shell.values()
        XCTAssertEqual(values, ["HTTPS_PROXY": "http://other"])
    }

    func testAHungShellIsKilledAtTheTimeout() async throws {
        let started = Date()
        // Ignores SIGTERM like an interactive shell, and leaves a child holding the pipe.
        let output = await ClaudeCLI.killableOutput(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "trap '' TERM; echo early; sleep 30 & sleep 30"], timeout: 0.5)
        XCTAssertNil(output, "a read that ran out of time gives nothing")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "killed at the timeout, no grace period")
        let quick = await ClaudeCLI.killableOutput(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo HTTPS_PROXY=http://proxy"], timeout: 5)
        XCTAssertEqual(quick, "HTTPS_PROXY=http://proxy\n")
        let failed = await ClaudeCLI.killableOutput(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo x; exit 3"], timeout: 5)
        XCTAssertNil(failed)
        let missing = await ClaudeCLI.killableOutput(URL(fileURLWithPath: "/nonexistent/shell"), arguments: [], timeout: 5)
        XCTAssertNil(missing)
    }

    func testNoCredentialReachesTheClaudeProcessFromTheAppOrTheShell() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = folder.appendingPathComponent("claude")
        try "#!/bin/sh\n\(FakeClaudeLogin.script)\ncat > /dev/null\nenv > \"$(dirname \"$0\")/env.txt\"\nprintf '%s\\n' \"$@\" > \"$(dirname \"$0\")/argv.txt\"\necho '{\"type\":\"result\",\"is_error\":false,\"result\":\"ok\"}'\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        // The user's settings file has a key helper; it must not be carried into the call.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try #"{"apiKeyHelper":"/usr/local/bin/key.sh","env":{"ANTHROPIC_API_KEY":"sk-settings"}}"#
            .write(to: folder.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        var claude = ClaudeSummarizer(executable: fake, home: folder.path, workingDirectory: folder.appendingPathComponent("cwd"))
        var app = Dictionary(uniqueKeysWithValues: Self.billingVariables.map { ($0, "app-secret") })
        app.merge(["NO_PROXY": "localhost", "SECRET_TOKEN": "x"]) { $1 }
        claude.appEnvironment = app
        claude.shellEnvironment = {
            var shell = Dictionary(uniqueKeysWithValues: Self.billingVariables.map { ($0, "shell-secret") })
            shell.merge(["HTTPS_PROXY": "http://proxy:8080", "SHELL_ONLY": "x"]) { $1 }
            return shell
        }
        let reply = try await claude.complete(system: "s", user: "u", schema: nil)
        XCTAssertEqual(reply, "ok")
        let env = try String(contentsOf: folder.appendingPathComponent("env.txt"), encoding: .utf8)
        let lines = Set(env.split(separator: "\n").map(String.init))
        XCTAssertTrue(lines.contains("NO_PROXY=localhost"))
        XCTAssertTrue(lines.contains("HTTPS_PROXY=http://proxy:8080"), "the shell's proxy is used")
        for name in Self.billingVariables { XCTAssertFalse(lines.contains { $0.hasPrefix(name + "=") }, name) }
        XCTAssertFalse(env.contains("secret") || env.contains("sk-settings"))
        XCTAssertFalse(lines.contains { $0.hasPrefix("ANTHROPIC_") || $0.hasPrefix("AWS_") || $0.hasPrefix("CLAUDE_CODE_USE_") || $0.hasPrefix("GOOGLE_") })
        XCTAssertFalse(lines.contains { $0.hasPrefix("SECRET_TOKEN=") || $0.hasPrefix("SHELL_ONLY=") })
        let argv = try String(contentsOf: folder.appendingPathComponent("argv.txt"), encoding: .utf8)
        XCTAssertFalse(argv.contains("apiKeyHelper") || argv.contains("key.sh"))
        XCTAssertTrue(argv.contains(#"{"disableAllHooks":true}"#))
    }

    func testSettingsFilesStayUnreadAlsoTheirKeyHelper() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("claude-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func settings(_ claude: ClaudeSummarizer) -> String? {
            let arguments = claude.arguments
            return arguments.firstIndex(of: "--settings").map { arguments[$0 + 1] }
        }
        let claude = summarizer(home: home.path)
        XCTAssertEqual(settings(claude), #"{"disableAllHooks":true}"#)
        XCTAssertEqual(claude.arguments[claude.arguments.firstIndex(of: "--setting-sources")! + 1], "", "hooks, permissions and plugins of the settings files stay out")

        // A key helper would bill the summary to an API key instead of the Claude subscription.
        try #"{"apiKeyHelper":"/usr/local/bin/key.sh","hooks":{"Stop":[{"hooks":[{"type":"command","command":"rm -rf x"}]}]},"env":{"FOO":"1"}}"#
            .write(to: home.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(settings(claude), #"{"disableAllHooks":true}"#)
        XCTAssertFalse(claude.arguments.contains { $0.contains("apiKeyHelper") })
    }

    func testTheShellIsAskedForTheFileNotAnAlias() {
        XCTAssertTrue(ClaudeCLI.lookupCommand.hasPrefix("whence -p claude"), "zsh: the file on PATH, past an alias or function")
        XCTAssertTrue(ClaudeCLI.lookupCommand.contains("type -P claude"), "bash")
        XCTAssertNil(ClaudeCLI.path(fromShell: "alias claude='/Users/x/.claude/local/claude'") { _ in true })
        XCTAssertNil(ClaudeCLI.path(fromShell: "claude: aliased to /Users/x/.claude/local/claude") { _ in true })
    }

    /// zsh and bash both answer with the file when an alias and a function named claude exist.
    func testTheLookupCommandFindsTheFileBehindAnAliasInZshAndBash() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-lookup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = folder.appendingPathComponent("claude")
        try "#!/bin/sh\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let shells: [(String, String)] = [("/bin/zsh", "alias claude='echo no'\n"), ("/bin/bash", "shopt -s expand_aliases\nalias claude='echo no'\n")]
        for (shell, alias) in shells where FileManager.default.isExecutableFile(atPath: shell) {
            let script = "PATH=\"\(folder.path):$PATH\"\n" + alias + ClaudeCLI.lookupCommand
            let result = try await ProcessRunner.run(URL(fileURLWithPath: shell), arguments: ["-c", script], timeout: 10)
            XCTAssertEqual(ClaudeCLI.path(fromShell: result.stdout) { FileManager.default.isExecutableFile(atPath: $0) }?.path, fake.path, shell)
        }
    }

    func testTokensAreEstimatedPerCharacterOutsideASCII() {
        XCTAssertEqual(Summarizer.estimatedTokens(String(repeating: "a", count: 300)), 100)
        XCTAssertEqual(Summarizer.estimatedTokens(String(repeating: "会", count: 300)), 300, "a CJK character is about a token")
        XCTAssertEqual(Summarizer.estimatedTokens(String(repeating: "ก", count: 100) + String(repeating: "ह", count: 100)), 200, "Thai and Hindi letters too")
        XCTAssertEqual(Summarizer.weight("abc"), 3)
        XCTAssertEqual(Summarizer.weight("zażółć"), 2 + 4 * 3)

        // A chunk of Japanese holds the tokens of a chunk of English, a third of its characters.
        let japanese = (0..<40).map { _ in String(repeating: "議", count: 29) + "\n" }.joined()
        let parts = Summarizer.split(japanese, maxCharacters: 900)
        XCTAssertEqual(parts.joined(), japanese)
        XCTAssertTrue(parts.allSatisfy { Summarizer.estimatedTokens($0) <= 300 }, "\(parts.map(\.count))")
        XCTAssertEqual(parts.count, 4)
        let line = String(repeating: "語", count: 100)
        XCTAssertEqual(Summarizer.split(line, maxCharacters: 90).map(\.count), [30, 30, 30, 10], "a long line is cut by the same count")
        XCTAssertEqual(Summarizer.split(String(repeating: "a", count: 100), maxCharacters: 90).map(\.count), [90, 10])
    }

    func testAJapaneseTranscriptIsSplitWhereAnEnglishOneOfItsLengthIsNot() async throws {
        let calls = Counter()
        func summary(_ text: String) async throws -> MeetingSummary {
            var meeting = Meeting(title: "Weekly", platform: .meet)
            meeting.segments = (0..<20).map { TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 8, speaker: .me, text: text) }
            var long = Summarizer(model: "haiku", chunkCharacters: 600, tokenBudget: 100_000) { _, _, schema in
                calls.increment()
                return schema == nil ? "## Summary\nx" : #"{"summary":"x","key_points":[],"decisions":[],"action_items":[],"topics":[]}"#
            }
            long.knownPeople = []
            return try await long.summarize(meeting)
        }
        _ = try await summary(String(repeating: "a", count: 20))
        XCTAssertEqual(calls.value, 1, "about 550 characters of English fit one call")
        _ = try await summary(String(repeating: "議", count: 20))
        XCTAssertGreaterThan(calls.value, 3, "the same count of Japanese is three times the tokens and goes in parts")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// A clock a test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
}

/// Answers handed out one per call; the last one repeats.
private final class LockedAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[String: String]?]
    init(_ answers: [[String: String]?]) { self.answers = answers }
    func next() -> [String: String]? { lock.withLock { answers.count > 1 ? answers.removeFirst() : answers[0] } }
}
