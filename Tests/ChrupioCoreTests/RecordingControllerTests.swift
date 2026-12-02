import Foundation
@testable import ChrupioCore
import XCTest

final class FakeRecorder: AudioRecording, @unchecked Sendable {
    private let lock = NSLock()
    var micLevel: Float = 0
    var systemLevel: Float = 0
    var systemPeakLevel: Float = 0
    var systemCaptureError: String?
    var writeError: String?
    var startError: Error?
    /// Errors for the first attempts, in order; later attempts use `startError`.
    var startErrors: [Error] = []
    private var attemptCount = 0
    var attempts: Int { lock.withLock { attemptCount } }
    var lost: Set<AudioChunk.Track> = []
    var lastChunks: [AudioChunk] = []
    /// While set, `stop` blocks until the test signals it: the recorder is still flushing.
    var stopGate: DispatchSemaphore?
    /// While set, `start` blocks until the test signals it: the audio engine is waiting for a device.
    var startGate: DispatchSemaphore?
    let onChunk: AudioRecorder.ChunkHandler
    private var state = (started: false, startedOnMain: false, stoppedBeforeStart: false, stoppedAt: Date?.none)
    var started: Bool { lock.withLock { state.started } }
    var startedOnMain: Bool { lock.withLock { state.startedOnMain } }
    var stoppedBeforeStart: Bool { lock.withLock { state.stoppedBeforeStart } }
    var stoppedAt: Date? { lock.withLock { state.stoppedAt } }

    init(onChunk: @escaping AudioRecorder.ChunkHandler) { self.onChunk = onChunk }

    func start(captureSystemAudio: Bool) throws {
        let onMain = Thread.isMainThread
        lock.withLock { attemptCount += 1 }
        startGate?.wait()
        let error = lock.withLock { startErrors.isEmpty ? startError : startErrors.removeFirst() }
        if let error { throw error }
        lock.withLock {
            state.started = true
            state.startedOnMain = onMain
        }
    }

    func stop(at requested: Date) -> [AudioChunk] {
        lock.withLock {
            state.stoppedBeforeStart = !state.started
            state.stoppedAt = requested
        }
        stopGate?.wait()
        return lock.withLock { lastChunks }
    }

    func reviveStalledTracks(now: Date) {}
    func lostTracks(now: Date) -> Set<AudioChunk.Track> { lost }
}

@MainActor
final class FakeRecordingEnvironment: RecordingControllerEnvironment {
    var captureSystemAudio = true
    var problem: String?
    var startError: Error?
    var startErrors: [Error] = []
    var microphoneAccess = MicrophoneAccess.allowed
    private(set) var accessRequests = 0
    private var accessAnswer: CheckedContinuation<Void, Never>?

    func requestMicrophoneAccess() async {
        accessRequests += 1
        await withCheckedContinuation { accessAnswer = $0 }
    }

    func answerMicrophone(_ access: MicrophoneAccess, problem: String? = nil) {
        microphoneAccess = access
        self.problem = problem
        accessAnswer?.resume()
        accessAnswer = nil
    }
    /// Given to the next recorder made, so its start blocks until the test signals.
    var startGate: DispatchSemaphore?
    private(set) var recorders: [FakeRecorder] = []
    private(set) var events: [String] = []
    private(set) var chunks: [AudioChunk] = []
    private(set) var lastChunks: [UUID: [AudioChunk]] = [:]
    /// Whether the meeting was already saved when the recorder was made and started.
    var savedBeforeStart: () -> Bool = { true }

    func makeRecorder(directory: URL, onChunk: @escaping AudioRecorder.ChunkHandler) -> AudioRecording {
        let recorder = FakeRecorder(onChunk: onChunk)
        recorder.startError = startError
        recorder.startErrors = startErrors
        recorder.startGate = startGate
        recorders.append(recorder)
        return recorder
    }
    func setupProblem() -> String? { problem }
    func prepare(_ meeting: inout Meeting, for candidate: MeetingCandidate) { meeting.attendees = ["Ann"] }
    func recordingStarted(_ meeting: Meeting, candidate: MeetingCandidate, manual: Bool) { events.append("started \(candidate.key)") }
    func recordingFailed(candidate: MeetingCandidate, manual: Bool) { events.append("failed") }
    func recordingStopped(_ meetingID: UUID, hadMeeting: Bool) { events.append("stopped \(hadMeeting)") }
    func chunkArrived(_ chunk: AudioChunk, for meetingID: UUID) { chunks.append(chunk) }
    func lastChunksArrived(_ chunks: [AudioChunk], for meetingID: UUID) {
        events.append("last chunks")
        lastChunks[meetingID] = chunks
    }
    func activityChanged() {}
}

final class FakeSleepHold: SleepHolding, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [ObjectIdentifier: String] = [:]
    var count: Int { lock.withLock { held.count } }
    func hold(reason: String) -> NSObjectProtocol {
        let token = NSObject()
        lock.withLock { held[ObjectIdentifier(token)] = reason }
        return token
    }
    func release(_ token: NSObjectProtocol) { _ = lock.withLock { held.removeValue(forKey: ObjectIdentifier(token as AnyObject)) } }
}

@MainActor
final class RecordingControllerTests: XCTestCase {
    private var saver: FakeSaver!
    private var library: MeetingLibrary!
    private var environment: FakeRecordingEnvironment!
    private var notifier: FakeNotifier!
    private var sleep: FakeSleepHold!
    private var controller: RecordingController!

    override func setUp() async throws {
        saver = FakeSaver()
        library = MeetingLibrary(saver: saver)
        environment = FakeRecordingEnvironment()
        notifier = FakeNotifier()
        sleep = FakeSleepHold()
        controller = RecordingController(library: library, sleepHold: sleep, limits: RecordingLimits(silence: 60, maximum: 3_600),
                                         startRetryDelays: [0, 0, 0])
        controller.environment = environment
        controller.notifier = notifier
    }

    private let meet = MeetingCandidate(key: "chrome-tab:1", platform: .meet, title: "Standup")

    private func chunk(_ index: Int, track: AudioChunk.Track = .mic) -> AudioChunk {
        AudioChunk(track: track, index: index, url: URL(fileURLWithPath: "/nonexistent/\(track)-\(index).wav"), startOffset: Double(index) * 30, duration: 30, rms: 0.1)
    }

    /// Starts a recording and waits until its recorder runs.
    private func startAndWait(_ candidate: MeetingCandidate, manual: Bool = false) async throws -> UUID {
        let id = try XCTUnwrap(controller.start(candidate, manual: manual))
        await controller.startTasks[id]?.value
        return id
    }

    /// The recorder can hang past the quit limit: the file must not still say "recording".
    func testAStopIsSavedBeforeTheRecorderHasStopped() async throws {
        let id = try await startAndWait(meet)
        let gate = DispatchSemaphore(value: 0)
        environment.recorders[0].stopGate = gate
        controller.stop()
        XCTAssertEqual(saver.saved.last?.id, id)
        XCTAssertEqual(saver.saved.last?.status, .transcribing)
        XCTAssertNotNil(saver.saved.last?.endedAt)
        gate.signal()
        await controller.stopAndWait()
    }

    func testStartSavesTheMeetingFirstThenRecords() async throws {
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        XCTAssertEqual(saver.saved.first?.id, id, "saved before audio")
        XCTAssertEqual(saver.saved.first?.attendees, ["Ann"])
        XCTAssertFalse(environment.recorders[0].started)
        XCTAssertEqual(controller.recording?.candidateKey, "chrome-tab:1", "counts as recording while the recorder starts")
        XCTAssertNil(controller.start(meet, manual: true), "one recording at a time")
        XCTAssertEqual(environment.events, [], "nothing is told it started yet")
        XCTAssertFalse(controller.tick(now: Date().addingTimeInterval(7_200)), "limits wait for the recorder too")
        gate.signal()
        await controller.startTasks[id]?.value
        XCTAssertTrue(environment.recorders[0].started)
        XCTAssertFalse(environment.recorders[0].startedOnMain, "building the audio engine can block; the menu must not")
        XCTAssertEqual(library.phases[id], .recording)
        XCTAssertEqual(environment.events, ["started chrome-tab:1"])
        XCTAssertEqual(notifier.titles, ["Taking notes"])
        XCTAssertNil(controller.startTasks[id])
        XCTAssertNil(controller.start(meet, manual: true), "one recording at a time")
    }

    func testRecorderThatCantStartLeavesAFailedMeeting() async throws {
        environment.startError = CocoaError(.featureUnsupported)
        let id = try XCTUnwrap(controller.start(meet, manual: true))
        XCTAssertNotNil(controller.recording)
        await controller.startTasks[id]?.value
        XCTAssertNil(controller.recording)
        XCTAssertEqual(library.meetings.first?.status, .failed)
        XCTAssertEqual(saver.saved.last?.status, .failed)
        XCTAssertTrue(library.lastError?.hasPrefix("Couldn't start recording") == true)
        XCTAssertEqual(environment.events, ["failed"])
        XCTAssertEqual(notifier.titles, ["Recording failed"])
        XCTAssertNil(library.phases[id])
        XCTAssertNotNil(controller.start(meet, manual: true), "a new recording may start after the failure")
    }

    /// A controller with its own limit and waits, for the retry and permission tests.
    private func useController(deadline: TimeInterval = 15, delays: [TimeInterval]) {
        controller = RecordingController(library: library, sleepHold: sleep, startDeadline: deadline, startRetryDelays: delays)
        controller.environment = environment
        controller.notifier = notifier
    }

    func testAMicrophoneErrorAtTheStartIsTriedAgainOnTheSameRecorder() async throws {
        environment.startErrors = [CocoaError(.featureUnsupported)]
        let id = try await startAndWait(meet)
        XCTAssertEqual(environment.recorders.count, 1)
        XCTAssertEqual(environment.recorders[0].attempts, 2)
        XCTAssertEqual(controller.recording?.meetingID, id)
        XCTAssertNil(environment.recorders[0].stoppedAt)
        XCTAssertEqual(environment.events, ["started chrome-tab:1"])
        XCTAssertEqual(notifier.titles, ["Taking notes"])
    }

    func testOnlyTheLastFailedAttemptIsReported() async throws {
        environment.startError = CocoaError(.featureUnsupported)
        let id = try await startAndWait(meet)
        XCTAssertEqual(environment.recorders[0].attempts, 4)
        XCTAssertNil(controller.recording)
        XCTAssertEqual(library.meeting(id)?.status, .failed)
        XCTAssertEqual(environment.events, ["failed"])
        XCTAssertEqual(notifier.titles, ["Recording failed"])
        XCTAssertEqual(notifier.posted.first?.important, true)
    }

    func testAStopBetweenAttemptsEndsTheStartAtOnce() async throws {
        useController(deadline: 120, delays: [60])
        environment.startError = CocoaError(.featureUnsupported)
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let tried = await until { environment.recorders[0].attempts == 1 }
        XCTAssertTrue(tried)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(controller.startTasks[id], "waiting for the next attempt")
        controller.stop(holdingOffSleep: true)
        let ended = await until { controller.startTasks[id] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(environment.recorders[0].attempts, 1)
        XCTAssertNil(controller.recording)
        XCTAssertEqual(environment.events, ["failed"])
        XCTAssertEqual(sleep.count, 0)
    }

    func testQuittingBetweenAttemptsEndsTheStartAtOnce() async throws {
        useController(deadline: 120, delays: [60])
        environment.startError = CocoaError(.featureUnsupported)
        let id = try XCTUnwrap(controller.start(meet, manual: true))
        let tried = await until { environment.recorders[0].attempts == 1 }
        XCTAssertTrue(tried)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(controller.startTasks[id], "waiting for the next attempt")
        controller.beginQuitting()
        let ended = await until { controller.startTasks[id] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(environment.recorders[0].attempts, 1)
        XCTAssertNil(controller.recording)
    }

    /// Guard: passes before the fix.
    func testARetryWithAlmostNoTimeLeftIsNotMade() async throws {
        useController(deadline: 5, delays: [4.5])
        environment.startError = CocoaError(.featureUnsupported)
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let ended = await until(timeout: 10) { controller.startTasks[id] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(environment.recorders[0].attempts, 1)
        XCTAssertFalse(library.lastError?.contains("didn't answer") == true, "the recorder's own error is kept")
    }

    func testThePermissionPromptDoesNotUseUpTheStartLimit() async throws {
        useController(deadline: 1, delays: [])
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        environment.microphoneAccess = .undecided
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let asked = await until { environment.accessRequests == 1 }
        XCTAssertTrue(asked)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(environment.recorders[0].attempts, 0)
        environment.answerMicrophone(.allowed)
        // An instant start can succeed even with no time left, so hold it briefly.
        let tried = await until { environment.recorders[0].attempts == 1 }
        XCTAssertTrue(tried)
        try await Task.sleep(nanoseconds: 100_000_000)
        gate.signal()
        await controller.startTasks[id]?.value
        XCTAssertTrue(environment.recorders[0].started)
        let meeting = try XCTUnwrap(library.meeting(id)), recording = try XCTUnwrap(controller.recording)
        XCTAssertGreaterThan(recording.startedAt.timeIntervalSince(meeting.startedAt), 0.25, "limits don't count the prompt")
        XCTAssertEqual(recording.lastAudible, recording.startedAt)
        XCTAssertEqual(environment.accessRequests, 1)
    }

    /// The lid closes or the call ends while macOS asks. The next start waits for the same prompt.
    func testAStopDuringThePromptIsANormalStopAndALateAnswerStartsNothing() async throws {
        environment.microphoneAccess = .undecided
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let asked = await until { environment.accessRequests == 1 }
        XCTAssertTrue(asked)
        let requested = Date().addingTimeInterval(-5)
        controller.stop(holdingOffSleep: true, requestedAt: requested)
        let stopped = await until { environment.lastChunks[id] != nil }
        XCTAssertTrue(stopped, "doesn't wait for the answer")
        XCTAssertNil(controller.recording)
        XCTAssertNil(controller.startTasks[id])
        XCTAssertEqual(library.meeting(id)?.endedAt, requested)
        XCTAssertEqual(environment.events, ["stopped true", "last chunks"], "recordingFailed would change the detector")
        XCTAssertEqual(notifier.titles, [])
        XCTAssertEqual(sleep.count, 0)

        let next = try XCTUnwrap(controller.start(meet, manual: true))
        await settle()
        XCTAssertEqual(environment.accessRequests, 1, "one prompt at a time")
        environment.answerMicrophone(.allowed)
        await controller.startTasks[next]?.value
        XCTAssertEqual(environment.recorders.map(\.attempts), [0, 1])
        XCTAssertEqual(controller.recording?.meetingID, next)
    }

    func testQuittingDuringThePromptStartsNothing() async throws {
        environment.microphoneAccess = .undecided
        let id = try XCTUnwrap(controller.start(meet, manual: true))
        let asked = await until { environment.accessRequests == 1 }
        XCTAssertTrue(asked)
        controller.beginQuitting()
        let stopped = await until { environment.lastChunks[id] != nil }
        XCTAssertTrue(stopped, "quitting doesn't wait for the answer")
        environment.answerMicrophone(.allowed)
        await settle()
        XCTAssertEqual(environment.recorders.map(\.attempts), [0])
        XCTAssertNil(controller.recording)
    }

    func testDeniedAccessIsTriedOnceAndShowsTheExistingMessage() async throws {
        environment.microphoneAccess = .undecided
        environment.startError = CocoaError(.featureUnsupported)
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let asked = await until { environment.accessRequests == 1 }
        XCTAssertTrue(asked)
        environment.answerMicrophone(.denied, problem: "Microphone access is off.")
        await controller.startTasks[id]?.value
        XCTAssertEqual(environment.recorders[0].attempts, 1)
        XCTAssertEqual(library.meeting(id)?.error, "Couldn't start recording: Microphone access is off.")
        XCTAssertEqual(notifier.titles, ["Recording failed"])
        XCTAssertEqual(environment.accessRequests, 1)
    }

    /// Call audio can still record without the microphone.
    func testDeniedAccessStillRecordsAndSavesTheMessage() async throws {
        environment.microphoneAccess = .undecided
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let asked = await until { environment.accessRequests == 1 }
        XCTAssertTrue(asked)
        environment.answerMicrophone(.denied, problem: "Microphone access is off.")
        await controller.startTasks[id]?.value
        XCTAssertNotNil(controller.recording)
        XCTAssertEqual(library.meeting(id)?.error, "Microphone access is off.")
        XCTAssertEqual(notifier.titles, ["Chrupio needs setup", "Taking notes"])
    }

    /// A stop asked for while the recorder is still starting (the lid closes) is not lost: the recorder is stopped
    /// once it runs, never before, and the audio ends when the stop was asked for.
    func testStopWhileTheRecorderIsStartingStopsItOnceStarted() async throws {
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        let asked = Date().addingTimeInterval(-5)
        controller.stop(holdingOffSleep: true, requestedAt: asked)
        controller.stop()
        XCTAssertNotNil(controller.recording, "still starting")
        XCTAssertNil(controller.stopTasks[id])
        XCTAssertEqual(sleep.count, 1, "sleep is held off from the request on")
        gate.signal()
        await controller.stopAndWait()
        let recorder = environment.recorders[0]
        XCTAssertTrue(recorder.started)
        XCTAssertFalse(recorder.stoppedBeforeStart)
        XCTAssertEqual(recorder.stoppedAt, asked)
        XCTAssertEqual(library.meeting(id)?.endedAt, asked)
        XCTAssertNil(controller.recording)
        XCTAssertEqual(environment.events, ["started chrome-tab:1", "stopped true", "last chunks"])
        XCTAssertEqual(sleep.count, 0)
    }

    func testStopWhileAStartThatFailsIsInFlightLeavesAFailedMeeting() async throws {
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        environment.startError = CocoaError(.featureUnsupported)
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        controller.stop(holdingOffSleep: true)
        gate.signal()
        await controller.stopAndWait()
        XCTAssertNil(controller.recording)
        XCTAssertEqual(library.meeting(id)?.status, .failed)
        XCTAssertEqual(environment.events, ["failed"])
        XCTAssertNil(environment.recorders[0].stoppedAt, "a recorder that never started is not stopped")
        XCTAssertEqual(sleep.count, 0)
    }

    /// A hung audio device never lets the recorder start: after the deadline that is a failed start like any other,
    /// a stop asked for meanwhile is not left waiting, and a start that returns later is ignored and its recorder stopped.
    func testRecorderStillStartingAtTheDeadlineIsAFailedStart() async throws {
        controller = RecordingController(library: library, sleepHold: sleep, startDeadline: 0.2)
        controller.environment = environment
        controller.notifier = notifier
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        controller.stop(holdingOffSleep: true)
        XCTAssertNotNil(controller.recording, "still starting")
        await controller.stopAndWait()
        XCTAssertNil(controller.recording)
        XCTAssertNil(controller.startTasks[id])
        XCTAssertEqual(library.meeting(id)?.status, .failed)
        XCTAssertEqual(saver.saved.last?.status, .failed)
        XCTAssertTrue(library.lastError?.hasPrefix("Couldn't start recording: the audio device didn't answer") == true)
        XCTAssertEqual(environment.events, ["failed"])
        XCTAssertEqual(notifier.titles, ["Recording failed"])
        XCTAssertNil(library.phases[id])
        XCTAssertEqual(sleep.count, 0)
        XCTAssertFalse(controller.tick(now: Date().addingTimeInterval(7_200)))

        // The device answers after all.
        let hung = environment.recorders[0]
        gate.signal()
        let stopped = await until { hung.stoppedAt != nil }
        XCTAssertTrue(stopped, "a recorder nobody waits for must not keep the microphone")
        XCTAssertFalse(hung.stoppedBeforeStart)
        XCTAssertNil(controller.recording)
        XCTAssertEqual(environment.events, ["failed"], "the late start is not reported as a recording")
        XCTAssertEqual(library.meeting(id)?.status, .failed)
        environment.startGate = nil
        XCTAssertNotNil(controller.start(meet, manual: true), "a new recording may start after the failure")
        await controller.stopAndWait()
    }

    /// A call noticed while the app quits must not be recorded: nothing would stop it before the app exits.
    func testNothingStartsOnceQuittingBeginsWhileTheRunningRecordingIsSaved() async throws {
        let id = try await startAndWait(meet)
        let recorder = environment.recorders[0]
        let gate = DispatchSemaphore(value: 0)
        recorder.stopGate = gate
        recorder.lastChunks = [chunk(7)]
        controller.beginQuitting()
        XCTAssertEqual(controller.recording?.meetingID, id, "stopAndWait stops it")
        let quit = Task { await controller.stopAndWait() }
        let flushing = await until { recorder.stoppedAt != nil }
        XCTAssertTrue(flushing)
        XCTAssertNil(controller.recording)
        let zoom = MeetingCandidate(key: "zoom", platform: .zoom, title: nil)
        XCTAssertNil(controller.start(zoom, manual: false), "detected call, last chunks still being written")
        XCTAssertNil(controller.start(zoom, manual: true), "manual")
        gate.signal()
        await quit.value
        XCTAssertNil(controller.start(zoom, manual: false), "still refused once everything is saved")
        XCTAssertEqual(environment.recorders.count, 1)
        XCTAssertEqual(library.meetings.map(\.id), [id], "no empty meeting is left behind")
        XCTAssertEqual(environment.lastChunks[id]?.count, 1)
        XCTAssertNotNil(saver.saved.last?.endedAt)
        await controller.stopAndWait()
    }

    /// The recorder was still starting when the app began to quit: it is stopped once it runs, and its audio is saved.
    func testARecordingStillStartingWhenQuittingBeginsIsStoppedAndSaved() async throws {
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        let id = try XCTUnwrap(controller.start(meet, manual: false))
        environment.recorders[0].lastChunks = [chunk(0)]
        controller.beginQuitting()
        gate.signal()
        await controller.stopAndWait()
        XCTAssertTrue(environment.recorders[0].started)
        XCTAssertFalse(environment.recorders[0].stoppedBeforeStart)
        XCTAssertNotNil(environment.recorders[0].stoppedAt)
        XCTAssertEqual(environment.lastChunks[id]?.count, 1)
        XCTAssertNotNil(library.meeting(id)?.endedAt)
        XCTAssertNil(controller.recording)
    }

    /// The recorder pads its tracks to the time it is given: a stop that runs late must pass when it was asked for.
    func testStopPassesTheRequestTimeToTheRecorder() async throws {
        let id = try await startAndWait(meet)
        let asked = Date().addingTimeInterval(-30)
        controller.stop(holdingOffSleep: true, requestedAt: asked)
        await controller.stopAndWait()
        XCTAssertEqual(environment.recorders[0].stoppedAt, asked)
        XCTAssertEqual(library.meeting(id)?.endedAt, asked)
    }

    func testManualRecordingHasNoCandidateKey() async throws {
        _ = try await startAndWait(MeetingCandidate(key: "manual", platform: .other, title: nil), manual: true)
        XCTAssertNil(controller.recording?.candidateKey)
        XCTAssertNil(controller.recording?.sourceKey)
    }

    func testChunksAreCountedUntilTheyArrive() async throws {
        let id = try await startAndWait(meet)
        environment.recorders[0].onChunk(chunk(0))
        XCTAssertFalse(controller.deliveries.isEmpty(id), "in flight to the main actor")
        let arrived = await until { self.environment.chunks.count == 1 }
        XCTAssertTrue(arrived)
        XCTAssertTrue(controller.deliveries.isEmpty(id))
    }

    /// Stopping hands the recording over to transcription while the recorder is still flushing: the meeting is
    /// ended at once, counted as having a delivery outstanding (so it can't finish), and the sleep hold lasts
    /// until the final chunks are handed over.
    func testStopDuringHandoverWaitsForTheLastChunks() async throws {
        let id = try await startAndWait(meet)
        let recorder = environment.recorders[0]
        let gate = DispatchSemaphore(value: 0)
        recorder.stopGate = gate
        recorder.lastChunks = [chunk(7), chunk(7, track: .system)]
        controller.stop(holdingOffSleep: true)
        XCTAssertNil(controller.recording)
        XCTAssertEqual(library.meeting(id)?.status, .transcribing)
        XCTAssertNotNil(library.meeting(id)?.endedAt)
        XCTAssertEqual(library.phases[id], .stopping)
        XCTAssertFalse(controller.deliveries.isEmpty(id))
        XCTAssertEqual(sleep.count, 1)
        XCTAssertEqual(environment.events.last, "stopped true")
        XCTAssertNotNil(controller.stopTasks[id])
        // A new call may start while the old recorder flushes.
        _ = try await startAndWait(MeetingCandidate(key: "zoom", platform: .zoom, title: nil))
        gate.signal()
        let handed = await until { self.environment.lastChunks[id] != nil }
        XCTAssertTrue(handed)
        XCTAssertEqual(environment.lastChunks[id]?.count, 2)
        XCTAssertEqual(library.phases[id], .transcribing(discardIfShort: true))
        XCTAssertTrue(controller.deliveries.isEmpty(id))
        XCTAssertNil(controller.stopTasks[id])
        XCTAssertEqual(sleep.count, 0)
    }

    func testFinalWriteFailureIsShownOnTheMeeting() async throws {
        let id = try await startAndWait(meet)
        environment.recorders[0].writeError = "disk full"
        await controller.stopAndWait()
        XCTAssertEqual(library.meeting(id)?.error, RecordingSession.finalWriteMessage("disk full"))
        XCTAssertTrue(notifier.titles.contains("Recording incomplete"))
    }

    func testLostTrackWarnsThenNotesTheGapWhenItReturns() async throws {
        let id = try await startAndWait(meet)
        let recorder = environment.recorders[0]
        recorder.micLevel = 0.5
        recorder.lost = [.mic]
        XCTAssertFalse(controller.tick(now: Date()))
        XCTAssertEqual(library.meeting(id)?.error, RecordingController.lostTrackMessage(.mic))
        XCTAssertEqual(notifier.posted.last?.identifier, RecordingController.lostTrackNotification(.mic, id))
        recorder.lost = []
        _ = controller.tick(now: Date())
        XCTAssertEqual(notifier.removed, [RecordingController.lostTrackNotification(.mic, id)])
        XCTAssertTrue(library.meeting(id)?.error?.hasPrefix("Your microphone was lost") == true)
    }

    func testSilentDetectedRecordingIsStoppedButManualOneIsNot() async throws {
        let id = try await startAndWait(meet)
        environment.recorders[0].systemPeakLevel = 0.3
        XCTAssertFalse(controller.tick(now: Date().addingTimeInterval(30)))
        XCTAssertTrue(controller.tick(now: Date().addingTimeInterval(120)))
        XCTAssertNil(controller.recording)
        XCTAssertEqual(library.phases[id], .stopping)
        XCTAssertTrue(notifier.titles.contains("Recording stopped"))
        await controller.stopAndWait()

        _ = try await startAndWait(MeetingCandidate(key: "manual", platform: .other, title: nil), manual: true)
        environment.recorders[1].systemPeakLevel = 0.3
        XCTAssertFalse(controller.tick(now: Date().addingTimeInterval(120)), "manual recordings stop only manually")
        XCTAssertTrue(controller.tick(now: Date().addingTimeInterval(3_700)), "but never run past the maximum")
    }

    func testSilentCallAudioIsWarnedAboutOnce() async throws {
        let id = try await startAndWait(meet)
        environment.recorders[0].micLevel = 0.5
        _ = controller.tick(now: Date().addingTimeInterval(100))
        _ = controller.tick(now: Date().addingTimeInterval(102))
        XCTAssertEqual(notifier.titles.filter { $0 == "Can't hear the other participants" }.count, 1)
        XCTAssertTrue(library.meeting(id)?.error?.hasPrefix("No sound from the other participants") == true)
    }

    func testCallAudioThatStartsLaterCorrectsTheMessageOnceItIsHeard() async throws {
        let gap = "The call audio was lost for part of the call; that stretch has no audio from the others."
        let id = try await startAndWait(meet)
        let recorder = environment.recorders[0]
        recorder.micLevel = 0.5
        recorder.systemCaptureError = "Failed."
        _ = controller.tick(now: Date())
        XCTAssertEqual(library.meeting(id)?.error, "Only your microphone is recorded. Failed.")
        recorder.systemCaptureError = nil
        recorder.systemPeakLevel = 0.1
        _ = controller.tick(now: Date().addingTimeInterval(10))
        XCTAssertEqual(library.meeting(id)?.error, gap)
        _ = controller.tick(now: Date().addingTimeInterval(100))
        _ = controller.tick(now: Date().addingTimeInterval(102))
        XCTAssertEqual(library.meeting(id)?.error, gap)
        XCTAssertEqual(notifier.titles.filter { $0 == "Can't hear the other participants" }.count, 1)
    }

    /// Guard: passes before the fix. macOS can report that call audio started but deliver only silence.
    func testCallAudioThatStartsLaterButStaysSilentKeepsTheMessage() async throws {
        let id = try await startAndWait(meet)
        let recorder = environment.recorders[0]
        recorder.micLevel = 0.5
        recorder.systemCaptureError = "Failed."
        _ = controller.tick(now: Date())
        recorder.systemCaptureError = nil
        _ = controller.tick(now: Date().addingTimeInterval(100))
        _ = controller.tick(now: Date().addingTimeInterval(102))
        XCTAssertEqual(library.meeting(id)?.error, "Only your microphone is recorded. Failed.")
        XCTAssertEqual(notifier.titles.filter { $0 == "Can't hear the other participants" }.count, 1)
    }

    /// Guard: passes before the fix.
    func testCallAudioThatStartsLaterKeepsAnotherError() async throws {
        let id = try await startAndWait(meet)
        environment.recorders[0].systemCaptureError = "Failed."
        _ = controller.tick(now: Date())
        library.update(id) { $0.error = "Something else" }
        environment.recorders[0].systemCaptureError = nil
        environment.recorders[0].systemPeakLevel = 0.1
        _ = controller.tick(now: Date())
        XCTAssertEqual(library.meeting(id)?.error, "Something else")
    }
}
