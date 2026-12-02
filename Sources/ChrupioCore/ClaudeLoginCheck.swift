import Foundation

/// Permission for one `claude -p` call: `ClaudeSummarizer.run` asks for it just before each call, and it is never kept.
/// `ClaudeReadiness` is only for display and also reads the config file; it shares just the rule for when `auth status`
/// may run. Of what `auth status` prints, only `loggedIn` and `authMethod` are read, and none of it is logged, stored
/// or shown. A check that is unclear or can't start logs its fixed `Reason`.
enum ClaudeLoginCheck {
    enum Verdict: Equatable {
        /// Logged in with a Claude subscription. The only answer that lets a call start.
        case confirmed
        /// Logged out, or logged in some other way (API key, Console, cloud provider).
        case notLoggedIn
        /// The CLI lists its commands, and `auth` isn't one of them.
        case outdated
        /// One of the two commands couldn't be started, or `claude`'s interpreter is missing.
        case notStarted(Reason)
        /// Anything else: a timeout, a signal, a failed command, or output that can't be read or contradicts itself.
        case unclear(Reason)
    }

    /// Why a check was unclear or couldn't start, for the log: fixed texts, never anything the CLI printed.
    enum Reason: String {
        case helpNotStarted = "help: not started"
        case helpTimedOut = "help: timed out"
        case helpSignal = "help: ended by a signal"
        case helpFailed = "help: failed"
        case helpUnreadable = "help: unreadable list"
        case statusNotStarted = "auth status: not started"
        case statusTimedOut = "auth status: timed out"
        case statusSignal = "auth status: ended by a signal"
        case statusUnreadable = "auth status: unreadable answer"
        case statusExit = "auth status: the exit status disagrees"
        case statusStderr = "auth status: stderr disagrees or can't be read"
        case statusNoMethod = "auth status: no login method"
    }

    private struct Status: Decodable {
        var loggedIn: Bool
        var authMethod: String?
    }

    /// `run` starts `claude` with the given arguments and returns its result, or nil when it can't be started.
    /// An old CLI may take `auth status` as a prompt, so it only runs when the help clearly lists `auth`.
    static func verdict(run: @Sendable ([String]) async -> ProcessResult?) async -> Verdict {
        guard let help = await run(["--help"]), !lacksInterpreter(help) else { return .notStarted(.helpNotStarted) }
        guard !help.timedOut else { return .unclear(.helpTimedOut) }
        guard !help.killedBySignal else { return .unclear(.helpSignal) }
        guard help.status == 0 else { return .unclear(.helpFailed) }
        guard let commands = commands(inHelp: help.stdout) else { return .unclear(.helpUnreadable) }
        guard commands.contains("auth") else { return .outdated }
        guard let status = await run(["auth", "status"]), !lacksInterpreter(status) else { return .notStarted(.statusNotStarted) }
        return verdict(authStatus: status)
    }

    /// `#!/usr/bin/env node` without `node`: `env` starts, prints only this line and exits 127. Any other failure may
    /// come from Claude itself. Only for the check's own commands: a `-p` that ran is never said not to have started.
    private static func lacksInterpreter(_ result: ProcessResult) -> Bool {
        !result.timedOut && !result.killedBySignal && result.status == 127 && result.stdout.isEmpty
            && result.stderr.wholeMatch(of: /env: [^:\n]+: No such file or directory\n/) != nil
    }

    /// `claude auth status` exits 0 when logged in and 1 when not; an answer that disagrees with that, or with what
    /// stderr says, is unclear. So is a login with a NUL on stderr: that can be UTF-16, which can't be read here.
    /// So is one ended by a signal, whose number can look like an exit status: SIGHUP is 1.
    static func verdict(authStatus result: ProcessResult) -> Verdict {
        guard !result.timedOut else { return .unclear(.statusTimedOut) }
        guard !result.killedBySignal else { return .unclear(.statusSignal) }
        guard result.stdout.contains("{") else {
            return result.status == 1 && saysNotLoggedIn(result.stdout + "\n" + result.stderr) ? .notLoggedIn : .unclear(.statusUnreadable)
        }
        guard let status = status(in: result.stdout) else { return .unclear(.statusUnreadable) }
        guard result.status == (status.loggedIn ? 0 : 1) else { return .unclear(.statusExit) }
        guard status.loggedIn else { return .notLoggedIn }
        guard !result.stderr.utf8.contains(0), !saysNotLoggedIn(result.stderr) else { return .unclear(.statusStderr) }
        guard let method = status.authMethod else { return .unclear(.statusNoMethod) }
        return method == ClaudeReadiness.subscriptionAuthMethod ? .confirmed : .notLoggedIn
    }

    /// Not a localized search: in Turkish, "I" isn't a capital "i".
    private static func saysNotLoggedIn(_ text: String) -> Bool { text.range(of: "not logged in", options: .caseInsensitive) != nil }

    /// All of `stdout`, apart from whitespace around it, must be one JSON object, with neither key repeated.
    private static func status(in stdout: String) -> Status? {
        let data = Data(stdout.utf8)
        // The parsers below also read UTF-16 (which has NUL bytes here) and skip a byte order mark.
        guard !data.contains(0), data.first(where: { !" \t\r\n".utf8.contains($0) }) == UInt8(ascii: "{") else { return nil }
        // JSONDecoder doesn't check the values it isn't asked for, so the whole answer is parsed first.
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any], let keys = topLevelKeys(inObject: data),
              ["loggedIn", "authMethod"].allSatisfy({ key in keys.count { $0 == key } <= 1 }) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    /// The object's own keys with their escapes decoded, repeated ones included (the JSON parsers keep one of each).
    /// `data` is UTF-8 that JSONSerialization has read, so a string followed by a colon is a key. That parser allows
    /// trailing commas, which JSON doesn't. Nil when there is one, or when a key can't be read.
    private static func topLevelKeys(inObject data: Data) -> [String]? {
        let bytes = Array(data)
        var keys: [String] = []
        var depth = 0, index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ","):
                let next = bytes[(index + 1)...].first { !" \t\r\n".utf8.contains($0) }
                if next == UInt8(ascii: "}") || next == UInt8(ascii: "]") { return nil }
            case UInt8(ascii: "\""):
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
                guard index < bytes.count else { return nil }
                let next = bytes[(index + 1)...].first { !" \t\r\n".utf8.contains($0) }
                if depth == 1, next == UInt8(ascii: ":") {
                    guard let key = try? JSONDecoder().decode([String].self, from: Data("[".utf8 + bytes[start...index] + "]".utf8)).first else { return nil }
                    keys.append(key)
                }
            default: break
            }
            index += 1
        }
        return keys
    }

    /// The first names in the help's one `Commands:` section, or nil when the list can't be read clearly. The first
    /// command sets the indentation: deeper lines are wrapped descriptions, and any other line there must be a command.
    /// The section ends at the next unindented heading, or at a blank line followed by unindented text.
    static func commands(inHelp help: String) -> Set<String>? {
        let lines = help.components(separatedBy: "\n").map { $0.replacing(/[ ]+$/, with: "") }
        guard let heading = lines.firstIndex(of: "Commands:"), lines.lastIndex(of: "Commands:") == heading else { return nil }
        var names: Set<String> = []
        var indentation: Int?
        var afterGap = false
        for line in lines[(heading + 1)...] {
            if line.isEmpty {
                afterGap = indentation != nil
                continue
            }
            let spaces = line.prefix { $0 == " " }.count
            if spaces == 0 {
                guard afterGap || line.wholeMatch(of: /[A-Z].*:/) != nil else { return nil }
                break
            }
            if afterGap || spaces < indentation ?? 1 { return nil }
            if spaces > indentation ?? spaces { continue }
            indentation = spaces
            // "name|alias [options] <argument>  Description"; only `auth` must have the description.
            guard let command = line.dropFirst(spaces).wholeMatch(of: /([a-z][a-z0-9_-]*)(?:\|[a-z][a-z0-9_-]*)*(?: (?:\[[^\]]*\]|<[^>]*>))*( {2,}\S.*)?/),
                  command.1 != "auth" || command.2 != nil else { return nil }
            // As another command's alias, `auth status` would run that command.
            guard command.1 == "auth" || !command.0.prefix(while: { $0 != " " }).split(separator: "|").contains("auth") else { return nil }
            names.insert(String(command.1))
        }
        return names.isEmpty ? nil : names
    }
}
