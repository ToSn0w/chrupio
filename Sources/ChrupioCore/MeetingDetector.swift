import Foundation

/// Something that looks like an ongoing meeting.
public struct MeetingCandidate: Sendable, Equatable {
    /// Stable identity, e.g. "chrome-tab:42" or "zoom".
    public var key: String
    public var platform: Platform
    public var title: String?
    public var url: String?
    /// Key of a vaguer candidate for the same call (e.g. "Chrome holds the mic" for a Meet tab)
    /// whose recording this one should take over instead of starting a new meeting.
    public var replaces: String?
    /// Overrides the detector's end grace for this candidate.
    public var endGrace: TimeInterval?

    public init(key: String, platform: Platform, title: String? = nil, url: String? = nil, replaces: String? = nil, endGrace: TimeInterval? = nil) {
        self.key = key
        self.platform = platform
        self.title = title
        self.url = url
        self.replaces = replaces
        self.endGrace = endGrace
    }
}

/// What is being recorded when the detector checks for calls. A recorder that's still starting counts.
public enum RecordingKind: Sendable { case idle, automatic, manual }

/// Debounced start/stop decisions from periodic candidate snapshots.
public struct MeetingDetector: Sendable {
    public enum Action: Sendable, Equatable {
        case start(MeetingCandidate)
        /// The running recording now belongs to a more specific candidate.
        case handOver(MeetingCandidate)
        /// The recorded call is gone and another one is open: end the recording and start a new one for it.
        case switchTo(MeetingCandidate)
        case stop
    }

    /// How long a candidate must persist before recording starts.
    public var startDelay: TimeInterval
    /// How long the active meeting may be missing before recording stops.
    public var endGrace: TimeInterval

    public private(set) var active: MeetingCandidate?
    private var lastSeenActive: Date?
    private var firstSeen: [String: Date] = [:]
    /// The calls that were open when the active one was last seen. Any other call appeared after that.
    private var seenWithActive: Set<String> = []
    /// Meet codes open when the current recording started. A reload changes a call's key, but not its code.
    private var openMeetCodes: Set<String> = []

    public init(startDelay: TimeInterval = 3, endGrace: TimeInterval = 15) {
        self.startDelay = startDelay
        self.endGrace = endGrace
    }

    /// - Parameters:
    ///   - followsCalls: an automatic recording is running, so it can follow the same Meet code to a new key.
    ///   - switchesCalls: Auto is on too, so it can also switch to the next call.
    public mutating func update(candidates: [MeetingCandidate], now: Date, followsCalls: Bool = false,
                                switchesCalls: Bool = false) -> Action? {
        if let current = active {
            if let match = candidates.first(where: { $0.key == current.key }) {
                // Keep the freshest title/url (Meet fills the title in after joining).
                follow(match, among: candidates, now: now)
                return nil
            }
            // A reload or another tab gives the same call a new key. A readable code proves it's the same call.
            if followsCalls, now.timeIntervalSince(lastSeenActive ?? now) <= current.endGrace ?? endGrace,
               let code = current.meetCode, let same = candidates.first(where: { $0.meetCode == code }) {
                follow(same, among: candidates, now: now)
                return .handOver(same)
            }
            if let successor = candidates.first(where: { $0.replaces == current.key }) {
                follow(successor, among: candidates, now: now)
                return .handOver(successor)
            }
            if switchesCalls, let next = nextCall(after: current, in: candidates, now: now) {
                follow(next, among: candidates, now: now)
                openMeetCodes = Set(candidates.compactMap(\.meetCode))
                return .switchTo(next)
            }
            if now.timeIntervalSince(lastSeenActive ?? now) >= current.endGrace ?? endGrace {
                reset()
                return .stop
            }
            return nil
        }

        let keys = Set(candidates.map(\.key))
        firstSeen = firstSeen.filter { keys.contains($0.key) }
        for candidate in candidates {
            let since = firstSeen[candidate.key] ?? now
            firstSeen[candidate.key] = since
            if now.timeIntervalSince(since) >= startDelay {
                follow(candidate, among: candidates, now: now)
                openMeetCodes = Set(candidates.compactMap(\.meetCode))
                return .start(candidate)
            }
        }
        return nil
    }

    private mutating func follow(_ call: MeetingCandidate, among candidates: [MeetingCandidate], now: Date) {
        active = call
        lastSeenActive = now
        firstSeen = [:]
        seenWithActive = Set(candidates.map(\.key))
    }

    /// The call to switch to: open for `startDelay` while `current` is missing, and either Meet with a different code
    /// or not open when `current` was last seen. A Meet call open since the recording started never ends it early.
    /// A mic-only or desktop-app call (`app:`) could be `current` itself.
    private mutating func nextCall(after current: MeetingCandidate, in candidates: [MeetingCandidate], now: Date) -> MeetingCandidate? {
        let keys = Set(candidates.map(\.key))
        firstSeen = firstSeen.filter { keys.contains($0.key) }
        for candidate in candidates where !candidate.key.hasPrefix("app:") {
            let since = firstSeen[candidate.key] ?? now
            firstSeen[candidate.key] = since
            guard now.timeIntervalSince(since) >= startDelay else { continue }
            if let code = candidate.meetCode, openMeetCodes.contains(code) { continue }
            if let code = current.meetCode, let other = candidate.meetCode, code != other { return candidate }
            if !seenWithActive.contains(candidate.key) { return candidate }
        }
        return nil
    }

    /// The 2 s check. `mayStart` says whether a call may start recording by itself or take over a recording.
    public mutating func check(candidates: [MeetingCandidate], now: Date, autoRecord: Bool, recording: RecordingKind,
                               mayStart: (MeetingCandidate) -> Bool) -> Action? {
        guard autoRecord || recording == .automatic else {
            reset()
            return nil
        }
        switch recording {
        case .idle:
            // A stopped call that's still open must not keep another call from recording.
            if let current = active, !mayStart(current) { reset() }
            return update(candidates: candidates.filter(mayStart), now: now)
        case .automatic:
            // The recorded call is always kept, so a block can never end its recording.
            let recorded = active?.key
            return update(candidates: candidates.filter { $0.key == recorded || mayStart($0) }, now: now,
                          followsCalls: true, switchesCalls: autoRecord)
        case .manual:
            return update(candidates: candidates, now: now)
        }
    }

    /// Forget the active meeting without emitting `.stop` (e.g. after the user stopped manually).
    public mutating func reset() {
        active = nil
        lastSeenActive = nil
        firstSeen = [:]
        seenWithActive = []
        openMeetCodes = []
    }

    /// Mark a candidate as already handled so it doesn't start again until it disappears.
    public mutating func adopt(_ candidate: MeetingCandidate, now: Date) {
        active = candidate
        lastSeenActive = now
        firstSeen = [:]
        seenWithActive = []
        openMeetCodes = []
    }
}

/// Keeps the latest state reported by each Chrome tab.
public struct BrowserMeetingTracker: Sendable {
    public struct TabState: Sendable {
        public var event: ExtensionEvent
        public var lastSeen: Date
    }

    /// Heartbeats arrive every 3 s; after this long without one the tab is considered gone.
    public var staleAfter: TimeInterval
    public private(set) var tabs: [Int: TabState] = [:]
    /// `ts` of each tab's last "ended", so a heartbeat that was in flight can't revive the call.
    private var endedAt: [Int: Double] = [:]

    public init(staleAfter: TimeInterval = 12) {
        self.staleAfter = staleAfter
    }

    public mutating func record(_ event: ExtensionEvent, now: Date) {
        var event = event
        // The URL is opened from the app; only web meeting links belong there.
        if let url = event.url, URL(string: url)?.scheme?.lowercased() != "https" { event.url = nil }
        switch event.type {
        case .meeting:
            if let ts = event.ts, let ended = endedAt[event.tabId], ts <= ended { return }
            endedAt[event.tabId] = nil
            tabs[event.tabId] = TabState(event: event, lastSeen: now)
        case .ended:
            tabs[event.tabId] = nil
            endedAt[event.tabId] = event.ts ?? now.timeIntervalSince1970 * 1000
            if endedAt.count > 200, let oldest = endedAt.min(by: { $0.value < $1.value })?.key { endedAt[oldest] = nil }
        }
    }

    public static func key(tabId: Int, callId: Int?) -> String {
        "chrome-tab:\(tabId)" + (callId.map { "#\($0)" } ?? "")
    }

    public mutating func candidates(now: Date) -> [MeetingCandidate] {
        tabs = tabs.filter { now.timeIntervalSince($0.value.lastSeen) < staleAfter }
        return tabs
            .filter { $0.value.event.inMeeting == true }
            .sorted { $0.key < $1.key }
            .map { tabId, state in
                MeetingCandidate(key: Self.key(tabId: tabId, callId: state.event.callId), platform: state.event.platform,
                                 title: state.event.title, url: state.event.url, replaces: "app:chrome")
            }
    }

    public func state(forKey key: String) -> ExtensionEvent? {
        tab(forKey: key)?.event
    }

    /// When the tab last reported; each heartbeat carries fresh active speakers.
    public func lastSeen(forKey key: String) -> Date? {
        tab(forKey: key)?.lastSeen
    }

    /// The tab's state while it is still in the same call the key names.
    private func tab(forKey key: String) -> TabState? {
        guard key.hasPrefix("chrome-tab:") else { return nil }
        let id = key.dropFirst("chrome-tab:".count).split(separator: "#", maxSplits: 1).first.flatMap { Int($0) }
        guard let id, let state = tabs[id], Self.key(tabId: id, callId: state.event.callId) == key else { return nil }
        return state
    }
}
