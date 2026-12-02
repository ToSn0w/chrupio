import Foundation

public extension MeetingCandidate {
    /// The code in a Google Meet link, or nil when there isn't one that can be trusted.
    var meetCode: String? {
        guard platform == .meet, let url, let parts = URLComponents(string: url),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "meet.google.com",
              // "/abc-defg-hij/x" splits into "", "abc-defg-hij" and "x".
              let first = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst().first
        else { return nil }
        let code = first.lowercased()
        return code.range(of: "\\A[a-z]{3}-[a-z]{4}-[a-z]{3}\\z", options: .regularExpression) == nil ? nil : code
    }
}

/// What Stop keeps about a call: never a title, a name or a full URL.
public struct StopTarget: Codable, Hashable, Sendable {
    /// `.other` is a call known only from the browser's microphone, or another browser call that can't be told apart.
    public var platform: Platform
    public var meetCode: String?
    /// Found in the Teams or Slack desktop app, so closing every browser doesn't close it.
    public var desktopApp: Bool

    /// Nil for a manual recording with no call details.
    public init?(_ call: MeetingCandidate) {
        guard call.key != "manual" else { return nil }
        platform = call.platform
        meetCode = call.meetCode
        desktopApp = call.key.hasPrefix("app:") && call.key != "app:chrome"
    }

    var needsZoomClosed: Bool { platform == .zoom || platform == .other }

    func covers(_ call: StopTarget) -> Bool {
        // A microphone-only call could be any stopped call whose tab stopped reporting.
        if call.platform == .other { return true }
        if platform == .other { return !call.desktopApp }
        guard platform == call.platform else { return false }
        guard let meetCode, let other = call.meetCode else { return true }
        return meetCode == other
    }
}

/// The calls that must not start recording by themselves after Stop. Manual Start ignores this.
public struct StopBlocks: Sendable {
    /// The part that is saved.
    public struct Saved: Codable, Equatable, Sendable {
        public var lastStop: Date
        public var targets: Set<StopTarget>
    }

    public enum Match: Sendable, Equatable { case same, unclear }

    static let longest: TimeInterval = 12 * 3600
    static let closedFor: TimeInterval = 10 * 60

    /// Nil when nothing is blocked.
    public private(set) var saved: Saved?
    /// Tab keys with a call ID that Stop covered since launch. They only choose the menu text.
    private var stoppedKeys: Set<String> = []
    /// System uptime since which the apps have been confirmed closed; never saved.
    private var browsersClosedSince: TimeInterval?
    private var allClosedSince: TimeInterval?
    private var lastCheck: TimeInterval?

    public init(saved: Saved? = nil) {
        self.saved = saved
    }

    public mutating func stop(_ calls: [MeetingCandidate], now: Date) {
        _ = expire(now: now)
        let targets = (saved?.targets ?? []).union(calls.compactMap { StopTarget($0) })
        guard !targets.isEmpty else { return }
        saved = Saved(lastStop: now, targets: targets)
        stoppedKeys.formUnion(calls.map(\.key).filter { $0.hasPrefix("chrome-tab:") && $0.contains("#") })
        browsersClosedSince = nil
        allClosedSince = nil
    }

    /// Nil when the call may start by itself.
    public func match(_ call: MeetingCandidate) -> Match? {
        guard let saved, let target = StopTarget(call), saved.targets.contains(where: { $0.covers(target) }) else { return nil }
        if stoppedKeys.contains(call.key) { return .same }
        guard let code = target.meetCode else { return .unclear }
        return saved.targets.contains(where: { $0.meetCode == code }) ? .same : .unclear
    }

    /// Ends every block 12 hours after the latest Stop. Returns whether they ended.
    public mutating func expire(now: Date) -> Bool {
        guard let saved, now.timeIntervalSince(saved.lastStop) >= Self.longest else { return false }
        clear()
        return true
    }

    /// Ends the blocks whose time is up. `false` also means an app couldn't be checked. Returns whether any ended.
    public mutating func check(browsersClosed: Bool, zoomClosed: Bool, now: Date, uptime: TimeInterval) -> Bool {
        if expire(now: now) { return true }
        guard var current = saved else { return false }
        if let lastCheck, uptime - lastCheck > ExtensionSilenceWatch.longestTickGap {
            browsersClosedSince = nil
            allClosedSince = nil
        }
        lastCheck = uptime
        browsersClosedSince = browsersClosed ? browsersClosedSince ?? uptime : nil
        allClosedSince = browsersClosed && zoomClosed ? allClosedSince ?? uptime : nil
        let left = current.targets.filter { target in
            guard !target.desktopApp, let since = target.needsZoomClosed ? allClosedSince : browsersClosedSince else { return true }
            return uptime - since < Self.closedFor
        }
        guard left.count < current.targets.count else { return false }
        current.targets = left
        if left.isEmpty { clear() } else { saved = current }
        return true
    }

    private mutating func clear() { self = StopBlocks() }
}

/// `stop-blocks.json` in the app's support folder. Only this account can read it.
public enum StopFile {
    public enum Loaded: Equatable, Sendable {
        case blocks(StopBlocks.Saved?)
        /// It's there but can't be read, so its blocks are lost.
        case damaged
    }

    public static var url: URL { AppPaths.support.appendingPathComponent("stop-blocks.json") }

    public static func read(_ file: URL = url) -> Loaded {
        do {
            guard let data = try FilePermissions.readPrivately(file) else { return .blocks(nil) }
            return .blocks(try JSONDecoder().decode(StopBlocks.Saved.self, from: data))
        } catch {
            CoreLog.coordinator.error("can't read the stopped calls: \(error.localizedDescription, privacy: .public)")
            return .damaged
        }
    }

    /// Nil deletes the file. Throws when the change didn't reach the disk.
    public static func write(_ saved: StopBlocks.Saved?, to file: URL = url) throws {
        if let saved {
            try FilePermissions.writePrivately(JSONEncoder().encode(saved), to: file)
        } else if unlink(file.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
