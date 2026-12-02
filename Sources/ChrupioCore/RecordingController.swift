import Foundation
import Observation
import os

/// The recorder a recording drives: `AudioRecorder` in the app, a fake in tests.
public protocol AudioRecording: AnyObject, Sendable {
    var micLevel: Float { get }
    var systemLevel: Float { get }
    var systemPeakLevel: Float { get }
    var systemCaptureError: String? { get }
    var writeError: String? { get }
    func start(captureSystemAudio: Bool) throws
    /// Flushes and returns the last chunks; writes files, so never called on the main thread.
    /// - Parameter requested: when the stop was asked for; the tracks end there, however late this runs.
    func stop(at requested: Date) -> [AudioChunk]
    func reviveStalledTracks(now: Date)
    func lostTracks(now: Date) -> Set<AudioChunk.Track>
}

extension AudioRecorder: AudioRecording {}

/// Keeps the Mac awake (and the app from being terminated) while the last audio of a sleep-triggered stop is written.
public protocol SleepHolding: AnyObject, Sendable {
    func hold(reason: String) -> NSObjectProtocol
    func release(_ token: NSObjectProtocol)
}

public final class ProcessSleepHold: SleepHolding, Sendable {
    public init() {}
    public func hold(reason: String) -> NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .suddenTerminationDisabled], reason: reason)
    }
    public func release(_ token: NSObjectProtocol) { ProcessInfo.processInfo.endActivity(token) }
}

/// The recorder didn't start in time: an audio device that never answers would otherwise hold the recording forever.
public struct RecorderStartTimedOut: LocalizedError, Equatable {
    public let seconds: TimeInterval
    public init(seconds: TimeInterval) { self.seconds = seconds }
    public var errorDescription: String? {
        "the audio device didn't answer within \(Int(seconds)) seconds. Reconnect the microphone or headset, or pick another input in System Settings > Sound, then start the recording again."
    }
}

/// The recorder couldn't start and microphone access is off: shows that message instead of a Core Audio error.
private struct MicrophoneDenied: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// How one recorder start ended, shared by the start (off the main thread) and its deadline.
private enum RecorderStart {
    case running
    case finished(Error?)
    /// The deadline passed first; a start that returns now is too late and its recorder is stopped.
    case givenUp
}

/// Counts chunks the audio queue has handed to the main actor but that haven't arrived yet,
/// so a meeting isn't finished while its last chunks are in flight.
public final class ChunkDeliveries: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: [UUID: Int]())
    public init() {}
    public func add(_ meetingID: UUID) { counts.withLock { $0[meetingID, default: 0] += 1 } }
    public func remove(_ meetingID: UUID) {
        counts.withLock {
            $0[meetingID, default: 1] -= 1
            if $0[meetingID] == 0 { $0[meetingID] = nil }
        }
    }
    public func isEmpty(_ meetingID: UUID) -> Bool { counts.withLock { $0[meetingID] == nil } }
}

/// Notices that the call page stopped saying who speaks while the recording goes on, so the user can bring the
/// names back. One per recording; it fires once.
public struct SpeakerNamesWatch: Sendable, Equatable {
    /// How long the page may report a limited view before the user is told.
    public static let limitedViewGrace: TimeInterval = 60
    /// How long a page that named speakers may send nothing before the user is told.
    public static let silenceGrace: TimeInterval = 90

    public static let title = "Speaker names stopped arriving"

    public static func body(platform: Platform) -> String {
        platform == .slack
            ? "Reopen the huddle window in Slack to get names again. The recording continues."
            : "Keep the call's tab open and visible to get names again. The recording continues."
    }

    /// Since when every state the page sent said its view is limited; nil while it is not.
    public private(set) var limitedSince: Date?
    /// When the page last sent any state for this call.
    public private(set) var lastState: Date?
    /// The page named a speaker at least once in this call.
    public private(set) var reportedSpeakers = false
    public private(set) var notified = false

    public init() {}

    /// One state of the recorded call arrived from the page.
    public mutating func record(limitedView: Bool, hasSpeakers: Bool, now: Date) {
        lastState = now
        if hasSpeakers { reportedSpeakers = true }
        if !limitedView { limitedSince = nil } else if limitedSince == nil { limitedSince = now }
    }

    /// True once per recording: the view has been limited for `limitedViewGrace`, or a page that named speakers
    /// has sent nothing for `silenceGrace`.
    public mutating func shouldNotify(now: Date) -> Bool {
        guard !notified else { return false }
        let limited = limitedSince.map { now.timeIntervalSince($0) >= Self.limitedViewGrace } ?? false
        let silent = reportedSpeakers && (lastState.map { now.timeIntervalSince($0) >= Self.silenceGrace } ?? false)
        guard limited || silent else { return false }
        notified = true
        return true
    }
}

/// The call being recorded now.
public struct ActiveRecording {
    public var meetingID: UUID
    public var recorder: AudioRecording
    /// Detector key that started it; nil for manual recordings.
    public var candidateKey: String?
    /// Where attendees, title and speakers come from; set for manual recordings of a detected call too.
    public var sourceKey: String?
    public var startedAt: Date
    public var lastAudible: Date
    public var warnedNoSystemAudio = false
    /// The call-audio start error shown; replaced once call audio is heard.
    public var systemStartMessage: String?
    public var warnedWriteError = false
    public var warnedNoSpeakers = false
    /// Whether the call page still says who speaks; a new recording starts a new watch.
    public var namesWatch = SpeakerNamesWatch()
    /// Tracks whose device has delivered nothing for a while; warned about until they return.
    public var lostTracks: Set<AudioChunk.Track> = []
    /// Speaker events change every tick; saving them is throttled to this.
    public var lastLivePersist = Date.distantPast
    /// Who is talking now; stored in the meeting when the speakers change or before a save.
    public var speakerRun = SpeakerRun()

    public init(meetingID: UUID, recorder: AudioRecording, candidateKey: String?, sourceKey: String?, startedAt: Date = Date()) {
        self.meetingID = meetingID
        self.recorder = recorder
        self.candidateKey = candidateKey
        self.sourceKey = sourceKey
        self.startedAt = startedAt
        self.lastAudible = startedAt
    }
}

public enum MicrophoneAccess: Sendable, Equatable { case undecided, denied, allowed }

/// What the recording controller asks the rest of the app, and tells it.
@MainActor
public protocol RecordingControllerEnvironment: AnyObject {
    var captureSystemAudio: Bool { get }
    var microphoneAccess: MicrophoneAccess { get }
    /// Shows macOS's microphone prompt and returns once it is answered.
    func requestMicrophoneAccess() async
    func makeRecorder(directory: URL, onChunk: @escaping AudioRecorder.ChunkHandler) -> AudioRecording
    /// Problems that would leave the recording silent or untranscribed; shown on the meeting.
    func setupProblem() -> String?
    /// Fills in what the detector knows about the call (self name, attendees) before the meeting is first saved.
    func prepare(_ meeting: inout Meeting, for candidate: MeetingCandidate)
    /// The recorder runs; the meeting's transcriber can be fixed and early diagnostics written.
    func recordingStarted(_ meeting: Meeting, candidate: MeetingCandidate, manual: Bool)
    /// The recorder couldn't start; the detector should not retry this call.
    func recordingFailed(candidate: MeetingCandidate, manual: Bool)
    /// The call ended; its last chunks are being flushed. `hadMeeting` is false when the meeting was deleted.
    func recordingStopped(_ meetingID: UUID, hadMeeting: Bool)
    /// A chunk written during the call reached the main actor.
    func chunkArrived(_ chunk: AudioChunk, for meetingID: UUID)
    /// The recorder stopped and handed over its final chunks.
    func lastChunksArrived(_ chunks: [AudioChunk], for meetingID: UUID)
    /// Recording started or stopped: App Nap may need holding off or may be allowed again.
    func activityChanged()
}

/// Starts and stops recordings: the meeting is saved before any audio is written, the recorder starts off the main
/// thread (a headset still connecting can block it for seconds) and fails when it takes longer than a deadline, chunks are counted until they reach the main
/// actor, stopping flushes the recorder off the main thread (holding off sleep when the lid closed),
/// and while recording it warns about lost devices, silent call audio and failing writes, and ends a recording
/// left running after the call or for hours.
@MainActor
@Observable
public final class RecordingController {
    public private(set) var recording: ActiveRecording?

    @ObservationIgnored private let library: MeetingLibrary
    @ObservationIgnored public weak var environment: RecordingControllerEnvironment?
    @ObservationIgnored public weak var notifier: MeetingNotifying?
    @ObservationIgnored public let deliveries = ChunkDeliveries()
    @ObservationIgnored private let sleepHold: SleepHolding
    @ObservationIgnored private let limits: RecordingLimits
    /// Seconds the recorder may take to start; a hung audio device counts as a failed start after this.
    @ObservationIgnored private let startDeadline: TimeInterval
    /// Waits between start attempts, all within `startDeadline`.
    @ObservationIgnored private let startRetryDelays: [TimeInterval]
    /// Recorder starts still in flight. `recording` is already set, so a second start is refused meanwhile.
    @ObservationIgnored public private(set) var startTasks: [UUID: Task<Void, Never>] = [:]
    /// The open microphone prompt. It may outlive the recording that asked, so the next one waits for the same answer.
    @ObservationIgnored private var microphoneRequest: Task<Void, Never>?
    /// A stop asked for while the recorder was still starting; it runs once the start has been applied.
    @ObservationIgnored private var stopAfterStart: (meetingID: UUID, holdingOffSleep: Bool, requestedAt: Date)?
    /// Used instead of `stop()` when a limit ends the recording, so the app can save a block for the call first.
    @ObservationIgnored public var limitStop: (@MainActor () -> Void)?
    /// The recording a limit has already ended. `limitStop` may take a moment, and the user is told only once.
    @ObservationIgnored private var stoppedAtLimit: UUID?
    /// Stop was requested while the recorder was starting. It stops once the start ends.
    public var isStopPending: Bool { stopAfterStart != nil && stopAfterStart?.meetingID == recording?.meetingID }
    /// Recorder stops still flushing their last chunks; quitting waits for them.
    @ObservationIgnored public private(set) var stopTasks: [UUID: Task<Void, Never>] = [:]
    /// Set once the app begins to quit and never cleared: a recording started after `stopAndWait` would be cut off.
    @ObservationIgnored public private(set) var isQuitting = false
    /// Held from a sleep-triggered stop until its last chunks are written.
    @ObservationIgnored public private(set) var sleepActivities: [UUID: NSObjectProtocol] = [:]

    public init(library: MeetingLibrary, sleepHold: SleepHolding = ProcessSleepHold(), limits: RecordingLimits = RecordingLimits(),
                startDeadline: TimeInterval = 15, startRetryDelays: [TimeInterval] = [0.5, 1, 2]) {
        self.library = library
        self.sleepHold = sleepHold
        self.limits = limits
        self.startDeadline = startDeadline
        self.startRetryDelays = startRetryDelays
    }

    public var isRecording: Bool { recording != nil }

    /// Changes the running recording (speaker runs, hand-over keys, warnings); nothing happens when none runs.
    public func modify(_ change: (inout ActiveRecording) -> Void) {
        guard recording != nil else { return }
        change(&recording!)
    }

    // MARK: Start

    /// Records `candidate`; manual recordings stop only manually. Returns the new meeting's id, nil when a recording
    /// already runs or the app is quitting. The recorder starts off the main thread: the recording counts as running
    /// at once, and if the recorder can't start, or hasn't after `startDeadline`, it is taken back (the meeting is
    /// then saved as failed and `lastError` says why).
    @discardableResult
    public func start(_ candidate: MeetingCandidate, manual: Bool) -> UUID? {
        guard !isQuitting, recording == nil, let environment else { return nil }
        var meeting = Meeting(title: candidate.title ?? candidate.platform.displayName, platform: candidate.platform, url: candidate.url)
        environment.prepare(&meeting, for: candidate)
        let meetingID = meeting.id
        let deliveries = deliveries
        let recorder = environment.makeRecorder(directory: library.store.audioDirectory(for: meetingID)) { [weak self] chunk in
            deliveries.add(meetingID)
            Task { @MainActor in self?.deliver(chunk, for: meetingID) }
        }
        let problem = environment.setupProblem()
        if let problem { meeting.error = problem }
        // Saved before any audio is written: a hang or crash after this point leaves a meeting, not an orphan folder.
        library.meetings.insert(meeting, at: 0)
        library.persist(meeting)
        recording = ActiveRecording(meetingID: meetingID, recorder: recorder, candidateKey: manual ? nil : candidate.key,
                                    sourceKey: candidate.key == "manual" ? nil : candidate.key)
        environment.activityChanged()
        let capture = environment.captureSystemAudio
        startTasks[meetingID] = Task { [weak self] in
            await self?.runStart(meeting, recorder: recorder, candidate: candidate, manual: manual, problem: problem,
                                 captureSystemAudio: capture)
        }
        return meetingID
    }

    /// Asks for microphone access if macOS never has, then starts the recorder. The time limit starts after the answer.
    private func runStart(_ meeting: Meeting, recorder: AudioRecording, candidate: MeetingCandidate, manual: Bool,
                          problem: String?, captureSystemAudio: Bool) async {
        let meetingID = meeting.id
        var problem = problem
        if environment?.microphoneAccess == .undecided {
            guard await askForMicrophone(meetingID) else {
                // Nothing was started: end it like any stopped recording, which leaves the detector as the stop left it.
                let request = stopAfterStart?.meetingID == meetingID ? stopAfterStart : nil
                if request != nil { stopAfterStart = nil }
                startTasks[meetingID] = nil
                stop(holdingOffSleep: request?.holdingOffSleep ?? false, requestedAt: request?.requestedAt ?? Date())
                return
            }
            let before = problem
            problem = environment?.setupProblem()
            if let problem, problem != before { library.update(meetingID) { $0.error = problem } }
            // The silence, length and no-sound checks must not count the time the prompt was open. The meeting and
            // the recorder's clock keep their start, so audio and speaker times still match.
            let now = Date()
            modify {
                $0.startedAt = now
                $0.lastAudible = now
            }
        }
        let denied = environment?.microphoneAccess == .denied
        var failure = await startWithRetries(recorder, meetingID: meetingID, captureSystemAudio: captureSystemAudio,
                                             delays: denied ? [] : startRetryDelays)
        if failure != nil, denied, let problem { failure = MicrophoneDenied(message: problem) }
        finishStarting(meeting, candidate: candidate, manual: manual, problem: problem, failure: failure)
    }

    /// Returns false if the start is no longer wanted. The prompt stays open then, but its answer starts nothing.
    private func askForMicrophone(_ meetingID: UUID) async -> Bool {
        guard !startCancelled(meetingID), let environment else { return false }
        if microphoneRequest == nil {
            microphoneRequest = Task { [weak self] in
                await environment.requestMicrophoneAccess()
                self?.microphoneRequest = nil
            }
        }
        return await wait(meetingID) { microphoneRequest == nil }
    }

    /// Tries the same recorder again after an error. A timeout is never retried: that attempt may still be running,
    /// and if it succeeds late, it stops the recorder.
    private func startWithRetries(_ recorder: AudioRecording, meetingID: UUID, captureSystemAudio: Bool,
                                  delays: [TimeInterval]) async -> Error? {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(startDeadline))
        var delays = delays
        while true {
            let left = max(0, clock.now.duration(to: end) / Duration.seconds(1))
            guard let failure = await Self.startRecorder(recorder, captureSystemAudio: captureSystemAudio,
                                                         deadline: left, limit: startDeadline) else { return nil }
            guard !(failure is RecorderStartTimedOut), !delays.isEmpty else { return failure }
            let next = clock.now.advanced(by: .seconds(delays.removeFirst()))
            // At least 1 s must be left, or a short last attempt could replace the real error with a timeout.
            guard next.advanced(by: .seconds(1)) <= end, await wait(meetingID, until: { clock.now >= next }) else { return failure }
            CoreLog.coordinator.notice("trying the recorder of \(meetingID, privacy: .public) again: \(failure.localizedDescription, privacy: .public)")
        }
    }

    /// Stop, sleep and the end of a detected call all go through `stop()`, which saves its request during a start.
    private func startCancelled(_ meetingID: UUID) -> Bool { isQuitting || stopAfterStart?.meetingID == meetingID }

    /// Waits for `done`. Returns false as soon as the start is no longer wanted.
    private func wait(_ meetingID: UUID, until done: () -> Bool) async -> Bool {
        while !startCancelled(meetingID), !done() { try? await Task.sleep(nanoseconds: 50_000_000) }
        return !startCancelled(meetingID)
    }

    /// Starts the recorder off the main thread and returns why it failed, nil once it runs. A start still blocked at
    /// the deadline (a hung audio device) fails with `RecorderStartTimedOut`; if it returns later after all, its
    /// recorder is stopped and what it recorded is dropped.
    /// - Parameter limit: the whole start's limit, for the message; `deadline` is what is left of it.
    nonisolated private static func startRecorder(_ recorder: AudioRecording, captureSystemAudio: Bool,
                                                  deadline: TimeInterval, limit: TimeInterval) async -> Error? {
        let state = OSAllocatedUnfairLock(initialState: RecorderStart.running)
        let start: @Sendable () async -> Error? = {
            // Building the audio engine can block on Core Audio (a Bluetooth headset connecting): never on the main thread.
            await Task.detached(priority: .userInitiated) { () -> Error? in
                let failure: Error?
                do {
                    try recorder.start(captureSystemAudio: captureSystemAudio)
                    failure = nil
                } catch { failure = error }
                let tooLate = state.withLock { state -> Bool in
                    if case .givenUp = state { return true }
                    state = .finished(failure)
                    return false
                }
                // Nobody waits for this recorder any more: left running it would hold the microphone.
                if tooLate, failure == nil { _ = recorder.stop(at: Date()) }
                return failure
            }.value
        }
        do {
            return try await Deadline.run(seconds: deadline, start)
        } catch {
            return state.withLock { state -> Error? in
                // The start came back just as the deadline passed: its result stands.
                if case .finished(let failure) = state { return failure }
                state = .givenUp
                return RecorderStartTimedOut(seconds: limit)
            }
        }
    }

    /// The recorder started or couldn't; a stop asked for meanwhile runs after this, so it always finds a started recorder.
    private func finishStarting(_ meeting: Meeting, candidate: MeetingCandidate, manual: Bool, problem: String?, failure: Error?) {
        let meetingID = meeting.id
        startTasks[meetingID] = nil
        let stopRequest = stopAfterStart?.meetingID == meetingID ? stopAfterStart : nil
        if stopRequest != nil { stopAfterStart = nil }
        if let failure {
            if recording?.meetingID == meetingID { recording = nil }
            if let activity = sleepActivities.removeValue(forKey: meetingID) { sleepHold.release(activity) }
            // Saves the meeting as it is now, then again as failed; one deleted meanwhile stays deleted.
            if let current = library.meeting(meetingID), case .failed(_, let message) = RecordingSession.start(current, save: { saved in
                if let index = library.index(of: saved.id) { library.meetings[index] = saved }
                library.persist(saved)
            }, startRecorder: { throw failure }) {
                library.lastError = message
                notifier?.post(title: "Recording failed", body: message, important: true)
            }
            // Don't retry (and re-notify) every few seconds; wait until this call ends.
            environment?.recordingFailed(candidate: candidate, manual: manual)
            environment?.activityChanged()
            return
        }
        if let problem { notifier?.post(title: "Chrupio needs setup", body: problem) }
        library.phases.send(.recordingStarted, to: meetingID)
        environment?.recordingStarted(meeting, candidate: candidate, manual: manual)
        notifier?.post(title: "Taking notes", body: "Recording \(meeting.title). Open the menu bar icon to stop.")
        CoreLog.coordinator.info("started recording \(meetingID, privacy: .public) for \(candidate.key, privacy: .public)")
        if let stopRequest { stop(holdingOffSleep: stopRequest.holdingOffSleep, requestedAt: stopRequest.requestedAt) }
    }

    private func deliver(_ chunk: AudioChunk, for meetingID: UUID) {
        deliveries.remove(meetingID)
        environment?.chunkArrived(chunk, for: meetingID)
    }

    // MARK: Stop

    /// - Parameter holdingOffSleep: the Mac is about to sleep; keep it awake until the last chunks are on disk,
    ///   or a battery that dies during sleep loses them.
    /// - Parameter requestedAt: when the stop was asked for; the meeting and its audio end there.
    public func stop(holdingOffSleep: Bool = false, requestedAt: Date = Date()) {
        guard var current = recording else { return }
        let meetingID = current.meetingID
        if holdingOffSleep, sleepActivities[meetingID] == nil {
            sleepActivities[meetingID] = sleepHold.hold(reason: "Saving the last audio before sleep")
        }
        if startTasks[meetingID] != nil {
            // The recorder is still starting, and stopping it now would race its setup: `finishStarting` stops it.
            let earlier = stopAfterStart?.meetingID == meetingID ? stopAfterStart : nil
            stopAfterStart = (meetingID, holdingOffSleep || earlier?.holdingOffSleep == true, earlier?.requestedAt ?? requestedAt)
            return
        }
        recording = nil
        CoreLog.coordinator.info("stopping \(meetingID, privacy: .public)\(holdingOffSleep ? " before sleep" : "", privacy: .public)")
        for track in current.lostTracks { notifier?.remove(identifier: Self.lostTrackNotification(track, meetingID)) }
        let endedAt = requestedAt
        var hadMeeting = false
        if let index = library.index(of: meetingID) {
            RecordingSession.stopped(&library.meetings[index], openRun: current.speakerRun.close(), at: endedAt)
            // Saved now: if the recorder hangs while quitting, the file must not still say "recording".
            library.persist(library.meetings[index])
            library.phases.send(.stopRequested, to: meetingID)
            hadMeeting = true
        }
        // Counted as a delivery until the last chunks are queued, so the meeting can't finish without them.
        deliveries.add(meetingID)
        let recorder = current.recorder
        // Flushing the last chunks writes WAV files and can wait on the audio queue: never on the main thread.
        stopTasks[meetingID] = Task.detached(priority: .userInitiated) { [weak self] in
            // Padded to when the stop was asked for: this may run late, after a sleep that began meanwhile.
            let lastChunks = recorder.stop(at: endedAt)
            let failure = recorder.writeError
            await self?.finishStopping(meetingID, lastChunks: lastChunks, writeError: failure)
        }
        environment?.recordingStopped(meetingID, hadMeeting: hadMeeting)
    }

    /// Refuses every new recording from now on. One already running or starting is left for `stopAndWait`.
    public func beginQuitting() { isQuitting = true }

    /// Stops the recording and waits for every recorder stop still flushing its last chunks, including one
    /// started just before, and for a recorder still starting (it is stopped once it has started).
    public func stopAndWait() async {
        stop()
        while let (_, task) = startTasks.first { await task.value }
        while let (_, task) = stopTasks.first { await task.value }
    }

    private func finishStopping(_ meetingID: UUID, lastChunks: [AudioChunk], writeError: String?) {
        defer {
            if let activity = sleepActivities.removeValue(forKey: meetingID) { sleepHold.release(activity) }
        }
        CoreLog.coordinator.info("stopped \(meetingID, privacy: .public): \(lastChunks.count, privacy: .public) final chunks")
        stopTasks[meetingID] = nil
        deliveries.remove(meetingID)
        library.phases.send(.lastChunksQueued, to: meetingID)
        if let index = library.index(of: meetingID) {
            if let failure = writeError {
                CoreLog.coordinator.error("final audio write failed for \(meetingID, privacy: .public): \(failure, privacy: .public)")
                let message = RecordingSession.finalWriteMessage(failure)
                library.meetings[index].error = message
                notifier?.post(title: "Recording incomplete", body: message, important: true)
            }
            library.persist(library.meetings[index])
        }
        // The final chunks are queued before checking for completion, or the meeting would finish without them.
        environment?.lastChunksArrived(lastChunks, for: meetingID)
    }

    // MARK: While recording

    /// The 2 s checks of a running recording. Returns whether the recording was ended (left running after the
    /// call, or for hours).
    public func tick(now: Date) -> Bool {
        // A recorder still starting has no tracks to check yet.
        guard let recording, startTasks[recording.meetingID] == nil else { return false }
        recording.recorder.reviveStalledTracks(now: now)
        checkLostTracks(now: now)
        checkSystemAudio(now: now)
        checkAudioWrites()
        return checkLimits(now: now)
    }

    /// macOS returns silence instead of an error when system audio recording isn't allowed.
    private func checkSystemAudio(now: Date) {
        if let current = recording, let shown = current.systemStartMessage, current.recorder.systemCaptureError == nil,
           current.recorder.systemPeakLevel > 0 {
            recording?.systemStartMessage = nil
            library.update(current.meetingID) { if $0.error == shown { $0.error = Self.callAudioGapMessage } }
        }
        guard var current = recording, environment?.captureSystemAudio == true, !current.warnedNoSystemAudio else { return }
        let message: String
        if let systemError = current.recorder.systemCaptureError {
            message = "Only your microphone is recorded. \(systemError)"
            current.systemStartMessage = message
        } else if now.timeIntervalSince(current.startedAt) > 90, current.recorder.systemPeakLevel == 0 {
            message = "No sound from the other participants yet. If they are talking, allow Chrupio in System Settings > Privacy & Security > Screen & System Audio Recording."
        } else {
            return
        }
        current.warnedNoSystemAudio = true
        recording = current
        library.update(current.meetingID) { if $0.error == nil { $0.error = message } }
        notifier?.post(title: "Can't hear the other participants", body: message)
    }

    /// Ends a recording left running after the call (both tracks silent) or for hours; returns whether it stopped.
    private func checkLimits(now: Date) -> Bool {
        guard let current = recording, current.meetingID != stoppedAtLimit else { return false }
        if max(current.recorder.micLevel, current.recorder.systemLevel) >= RecordingLimits.audibleLevel {
            recording?.lastAudible = now
            return false
        }
        guard let reason = limits.stopReason(startedAt: current.startedAt, lastAudible: current.lastAudible,
                                             detected: current.candidateKey != nil, now: now) else { return false }
        CoreLog.coordinator.info("auto-stopping \(current.meetingID, privacy: .public): \(reason, privacy: .public)")
        let title = library.meeting(current.meetingID)?.title ?? "Meeting"
        stoppedAtLimit = current.meetingID
        if let limitStop { limitStop() } else { stop() }
        notifier?.post(title: "Recording stopped", body: "\(title): \(reason)")
        return true
    }

    /// A track whose device is gone is recorded as silence: warn once it has been gone a while, and take the
    /// notification back when it returns. The menu bar icon turns red meanwhile, in case notifications are off.
    private func checkLostTracks(now: Date) {
        guard var current = recording else { return }
        let lost = current.recorder.lostTracks(now: now)
        guard lost != current.lostTracks else { return }
        for track in lost.subtracting(current.lostTracks) {
            let message = Self.lostTrackMessage(track)
            CoreLog.coordinator.error("\(track.rawValue, privacy: .public) track lost in \(current.meetingID, privacy: .public)")
            library.update(current.meetingID) { $0.error = message }
            notifier?.post(title: track == .mic ? "Microphone lost" : "Call audio lost", body: message, important: true,
                           identifier: Self.lostTrackNotification(track, current.meetingID))
        }
        for track in current.lostTracks.subtracting(lost) {
            CoreLog.coordinator.info("\(track.rawValue, privacy: .public) track back in \(current.meetingID, privacy: .public)")
            notifier?.remove(identifier: Self.lostTrackNotification(track, current.meetingID))
            let gap = track == .mic ? "Your microphone was lost for part of the call; that stretch has no audio from you."
                : Self.callAudioGapMessage
            library.update(current.meetingID) { if $0.error == Self.lostTrackMessage(track) { $0.error = gap } }
        }
        current.lostTracks = lost
        recording = current
    }

    private static let callAudioGapMessage = "The call audio was lost for part of the call; that stretch has no audio from the others."

    public static func lostTrackMessage(_ track: AudioChunk.Track) -> String {
        track == .mic
            ? "Your microphone stopped sending audio, so you're being recorded as silence. Check the headset, or pick another input in System Settings > Sound."
            : "The call audio stopped, so the other participants are being recorded as silence. Check the output device in System Settings > Sound."
    }

    public static func lostTrackNotification(_ track: AudioChunk.Track, _ meetingID: UUID) -> String {
        "lost-\(track.rawValue)-\(meetingID.uuidString)"
    }

    /// Audio that can't be written stays in memory, so tell the user to free space before it's lost.
    private func checkAudioWrites() {
        guard var current = recording else { return }
        let failure = current.recorder.writeError
        guard (failure != nil) != current.warnedWriteError else { return }
        current.warnedWriteError = failure != nil
        recording = current
        guard let failure else { return }
        let message = "Can't save audio to disk: \(failure) It's kept in memory for up to 20 minutes; free up disk space."
        library.update(current.meetingID) { $0.error = message }
        notifier?.post(title: "Recording can't be saved", body: message, important: true)
    }
}
