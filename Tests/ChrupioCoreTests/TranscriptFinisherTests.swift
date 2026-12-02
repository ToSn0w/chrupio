import Foundation
@testable import ChrupioCore
import XCTest

/// Never called: these tests feed chunk results straight in.
private struct UnusedEngines: SpeechEngines {
    func whisper(_ wav: URL, transcriber: Transcriber) async throws -> Transcription { throw CocoaError(.featureUnsupported) }
    func parakeet(_ wav: URL, language: String?, chunk: AudioChunk, vocabulary: [String], aliases: [String: [String]]) async throws -> Transcription {
        throw CocoaError(.featureUnsupported)
    }
    func removeEcho(_ chunk: AudioChunk) async -> URL? { nil }
}

@MainActor
final class FakeFinisherEnvironment: TranscriptFinisherEnvironment {
    var keepAudio = true
    var autoSummarize = true
    var minimumMeetingSeconds: TimeInterval = 60
    var preferredLanguage: String?
    var recordingMeetingID: UUID?
    var undelivered: Set<UUID> = []
    var chunks: [UUID: [AudioChunk]] = [:]
    private(set) var events: [String] = []
    private(set) var discarded: [UUID] = []
    private(set) var summarized: [UUID] = []

    func deliveriesDone(_ id: UUID) -> Bool { !undelivered.contains(id) }
    func savedChunks(_ id: UUID) -> [AudioChunk] { chunks[id] ?? [] }
    func pinEngines(_ id: UUID) { events.append("pin") }
    func applyContext(_ meeting: inout Meeting) {}
    func attributeVoices(_ meeting: inout Meeting) { events.append("voices") }
    func releaseEngines() { events.append("release") }
    func discard(_ meeting: Meeting) { discarded.append(meeting.id) }
    func summarizeTranscribed(_ id: UUID) { summarized.append(id) }
    func activityChanged() {}
}

@MainActor
final class TranscriptFinisherTests: XCTestCase {
    private var library: MeetingLibrary!
    private var environment: FakeFinisherEnvironment!
    private var notifier: FakeNotifier!
    private var finisher: TranscriptFinisher!

    override func setUp() async throws {
        library = MeetingLibrary(saver: FakeSaver())
        environment = FakeFinisherEnvironment()
        notifier = FakeNotifier()
        let transcription = TranscriptionScheduler(engines: UnusedEngines(), makeTranscriber: { Transcriber(model: WhisperModel.all[1]) })
        transcription.mayStart = { false }
        finisher = TranscriptFinisher(library: library, transcription: transcription,
                                      diarization: DiarizationScheduler { _ in Diarization(turns: [], centroids: [:]) })
        finisher.environment = environment
        finisher.notifier = notifier
    }

    private func meeting(seconds: TimeInterval) -> Meeting {
        let start = Date().addingTimeInterval(-3_600)
        let meeting = Meeting(title: "Call", platform: .meet, startedAt: start, endedAt: start.addingTimeInterval(seconds), status: .transcribing)
        library.add([meeting])
        return meeting
    }

    private func chunk(_ index: Int, track: AudioChunk.Track = .mic) -> AudioChunk {
        AudioChunk(track: track, index: index, url: URL(fileURLWithPath: "/nonexistent/\(track)-\(index).wav"), startOffset: Double(index) * 30, duration: 30, rms: 0.1)
    }

    private func stopped(_ id: UUID) {
        finisher.transcription.startFinishing(id)
        library.phases.send(.recordingStarted, to: id)
        library.phases.send(.stopRequested, to: id)
        library.phases.send(.lastChunksQueued, to: id)
    }

    func testShortRecordingIsDiscardedOnceTranscribed() {
        let short = meeting(seconds: 20)
        stopped(short.id)
        XCTAssertEqual(library.phases[short.id], .transcribing(discardIfShort: true))
        finisher.finishIfReady(short.id)
        XCTAssertEqual(environment.discarded, [short.id])
        XCTAssertEqual(notifier.titles, ["Recording discarded"])
        XCTAssertTrue(environment.summarized.isEmpty)
    }

    func testOnlyShortRecordingsFromASwitchAreKept() {
        let switched = meeting(seconds: 20)
        let ordinary = meeting(seconds: 20)
        finisher.keepShort.insert(switched.id)
        for id in [switched.id, ordinary.id] {
            stopped(id)
            finisher.finishIfReady(id)
        }
        XCTAssertEqual(library.meeting(switched.id)?.status, .done)
        XCTAssertEqual(environment.discarded, [ordinary.id])
    }

    func testAShortRecordingWithNotesIsKept() {
        for typed in [true, false] {
            let short = meeting(seconds: 20)
            stopped(short.id)
            library.update(short.id) {
                if typed { $0.typedNotes = "Call Anna" } else { $0.notes = [MeetingNote(author: "Claude", text: "Follow up")] }
            }
            finisher.finishIfReady(short.id)
            XCTAssertEqual(library.meeting(short.id)?.status, .done)
        }
        XCTAssertEqual(environment.discarded, [])
    }

    func testNotReadyWhileRecordingOrChunksAreStillArriving() {
        let call = meeting(seconds: 600)
        stopped(call.id)
        environment.undelivered = [call.id]
        finisher.finishIfReady(call.id)
        XCTAssertEqual(library.meeting(call.id)?.status, .transcribing)
        environment.undelivered = []
        environment.recordingMeetingID = UUID()
        finisher.finishIfReady(call.id)
        XCTAssertEqual(library.meeting(call.id)?.status, .transcribing)
        environment.recordingMeetingID = nil
        finisher.finishIfReady(call.id)
        XCTAssertEqual(library.meeting(call.id)?.status, .done)
    }

    /// An earlier meeting's diarization waits for the call being recorded and starts once it is over.
    func testQueuedDiarizationWaitsForTheCallToEnd() {
        let earlier = meeting(seconds: 600)
        environment.recordingMeetingID = UUID()
        finisher.diarization.enqueue(earlier.id, system: [chunk(0, track: .system)], failures: 0)
        XCTAssertFalse(finisher.diarization.queue.isRunning)
        XCTAssertEqual(finisher.diarization.queue.pending, [earlier.id])
        environment.recordingMeetingID = nil
        finisher.finishIfReady(UUID())
        XCTAssertTrue(finisher.diarization.queue.isRunning)
    }

    /// What recovery does with audio that queues nothing (a WAV whose sidecar was never written).
    func testRecoveredMeetingWithNoReadableChunksLeavesTranscribing() {
        let call = meeting(seconds: 600)
        finisher.retranscribe(call.id)
        XCTAssertFalse(finisher.queue.finishing.contains(call.id), "nothing was queued")
        XCTAssertEqual(library.meeting(call.id)?.status, .transcribing)
        finisher.transcription.startFinishing(call.id)
        finisher.finishIfReady(call.id)
        XCTAssertEqual(library.meeting(call.id)?.status, .done)
    }

    /// With Keep audio off, finishing deletes the audio folder. A recovered WAV without a sidecar was never
    /// transcribed, so it is the only copy of that part of the call: it stays, and the meeting says so.
    func testAudioThatWasNeverTranscribedIsKeptWithKeepAudioOff() async throws {
        environment.keepAudio = false
        let recovered = meeting(seconds: 600)
        let ordinary = meeting(seconds: 600)
        let files = FileManager.default
        let recoveredFolder = library.store.audioDirectory(for: recovered.id)
        let ordinaryFolder = library.store.audioDirectory(for: ordinary.id)
        defer { try? files.removeItem(at: library.store.root) }
        for folder in [recoveredFolder, ordinaryFolder] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let orphan = recoveredFolder.appendingPathComponent("mic-0001.wav")
        try Data([1, 2, 3]).write(to: orphan)
        // A chunk as the recorder leaves it: the WAV and the sidecar that describes it.
        let wav = ordinaryFolder.appendingPathComponent("system-0001.wav")
        try Data([1, 2, 3]).write(to: wav)
        let described = AudioChunk(track: .system, index: 1, url: wav, startOffset: 0, duration: 30, rms: 0)
        try JSONEncoder().encode(described).write(to: wav.deletingPathExtension().appendingPathExtension("json"))
        XCTAssertEqual(TranscriptFinisher.untranscribedAudio(in: recoveredFolder).map(\.lastPathComponent), ["mic-0001.wav"])
        XCTAssertEqual(TranscriptFinisher.untranscribedAudio(in: ordinaryFolder), [])

        // What recovery does: nothing can be queued, so the meeting is finished from the transcript it has.
        for id in [recovered.id, ordinary.id] {
            finisher.retranscribe(id)
            finisher.transcription.startFinishing(id)
            finisher.finishIfReady(id)
        }
        // The ordinary meeting was saved second, so once its audio is gone the first one's save has run too.
        let deleted = await until { !files.fileExists(atPath: ordinaryFolder.path) }
        XCTAssertTrue(deleted, "transcribed audio is still deleted with Keep audio off")
        XCTAssertTrue(files.fileExists(atPath: orphan.path))
        XCTAssertEqual(library.meeting(recovered.id)?.status, .done)
        XCTAssertEqual(library.meeting(recovered.id)?.error, TranscriptFinisher.untranscribedAudioMessage)
        XCTAssertNotEqual(library.meeting(ordinary.id)?.error, TranscriptFinisher.untranscribedAudioMessage)
    }

    func testLongMeetingWithSpeechCompletesAndIsSummarized() {
        let call = meeting(seconds: 600)
        library.update(call.id) { $0.segments = [TranscriptSegment(start: 0, end: 5, speaker: .me, text: "Hello")] }
        stopped(call.id)
        finisher.finishIfReady(call.id)
        XCTAssertEqual(library.meeting(call.id)?.status, .done)
        XCTAssertEqual(environment.summarized, [call.id])
        XCTAssertEqual(environment.events, ["release", "voices"])
        XCTAssertNil(library.phases[call.id])
    }

    func testMeetingWithoutSpeechNotifiesInsteadOfSummarizing() {
        let call = meeting(seconds: 600)
        stopped(call.id)
        finisher.finishIfReady(call.id)
        XCTAssertEqual(notifier.titles, ["No speech captured"])
        XCTAssertTrue(environment.summarized.isEmpty)
    }

    func testChunkStatisticsAreRecordedPerEngine() throws {
        let call = meeting(seconds: 600)
        finisher.transcription.startFinishing(call.id)
        let empty = TranscriptionPipeline.ChunkResult(segments: [], language: nil, speechCount: 0)
        finisher.finishChunk(chunk(0), meetingID: call.id, result: .success(empty), engine: .whisper, seconds: 6)
        finisher.finishChunk(chunk(1), meetingID: call.id, result: .success(empty), engine: .parakeet, seconds: 3)
        let stats = try XCTUnwrap(library.meeting(call.id)?.transcriptionStats)
        XCTAssertEqual(stats.whisperChunks, 1)
        XCTAssertEqual(stats.parakeetChunks, 1)
        XCTAssertEqual(stats.audioSeconds, 60)
        XCTAssertEqual(stats.computeSeconds, 9)
    }

    func testRetranscribeResetsTheStatistics() throws {
        let call = meeting(seconds: 600)
        let empty = TranscriptionPipeline.ChunkResult(segments: [], language: nil, speechCount: 0)
        finisher.transcription.startFinishing(call.id)
        finisher.finishChunk(chunk(0), meetingID: call.id, result: .success(empty), engine: .whisper, seconds: 6)
        XCTAssertEqual(library.meeting(call.id)?.transcriptionStats?.whisperChunks, 1)
        library.update(call.id) { $0.status = .done; $0.error = "Claude Code took too long to write the summary."; $0.summaryError = $0.error }
        environment.chunks[call.id] = [chunk(0)]
        finisher.retranscribe(call.id)
        XCTAssertNil(library.meeting(call.id)?.transcriptionStats)
        XCTAssertNil(library.meeting(call.id)?.error)
        XCTAssertNil(library.meeting(call.id)?.summaryError)
        finisher.finishChunk(chunk(0), meetingID: call.id, result: .success(empty), engine: .parakeet, seconds: 2)
        let stats = try XCTUnwrap(library.meeting(call.id)?.transcriptionStats)
        XCTAssertEqual(stats.whisperChunks, 0)
        XCTAssertEqual(stats.parakeetChunks, 1)
        XCTAssertEqual(stats.computeSeconds, 2)
    }

    func testFailedChunkOfARetranscribeKeepsTheLinesItCovered() throws {
        let call = meeting(seconds: 600)
        let old = TranscriptSegment(start: 2, end: 6, speaker: .me, text: "Old line")
        library.update(call.id) { $0.segments = [old]; $0.status = .done }
        environment.chunks[call.id] = [chunk(0)]
        finisher.retranscribe(call.id)
        XCTAssertEqual(library.meeting(call.id)?.segments.map(\.text), ["Old line"], "kept until it is redone")
        finisher.finishChunk(chunk(0), meetingID: call.id, result: .failure(TranscriberError.failed("whisper broke")))
        let stored = try XCTUnwrap(library.meeting(call.id))
        XCTAssertEqual(stored.segments.map(\.text), ["Old line"])
        XCTAssertTrue(stored.error?.hasPrefix("Part of the audio couldn't be transcribed") == true)
    }

    func testARetranscribeInterruptedByARestartKeepsTheLinesOfAChunkThatThenFails() throws {
        let saver = try XCTUnwrap(library.saver as? FakeSaver)
        let call = meeting(seconds: 600)
        let first = TranscriptSegment(start: 2, end: 6, speaker: .remote("Anna"), text: "Old one")
        let second = TranscriptSegment(start: 32, end: 36, speaker: .remote("Marek"), text: "Old two")
        library.update(call.id) { $0.segments = [first, second]; $0.status = .done }
        let chunks = [chunk(0, track: .system), chunk(1, track: .system)]
        environment.chunks[call.id] = chunks
        finisher.retranscribe(call.id)

        // Restart: only what was saved is left.
        let saved = try XCTUnwrap(saver.saved.last)
        XCTAssertEqual(saved.segments, [first, second])
        library = MeetingLibrary(saver: saver)
        library.add([saved])
        let transcription = TranscriptionScheduler(engines: UnusedEngines(), makeTranscriber: { Transcriber(model: WhisperModel.all[1]) })
        transcription.mayStart = { false }
        finisher = TranscriptFinisher(library: library, transcription: transcription,
                                      diarization: DiarizationScheduler { _ in Diarization(turns: [], centroids: [:]) })
        finisher.environment = environment
        finisher.retranscribe(call.id)
        let new = TranscriptSegment(start: 3, end: 7, speaker: .remote("Anna"), text: "New one")
        finisher.finishChunk(chunks[0], meetingID: call.id,
                             result: .success(.init(segments: [new], language: nil, speechCount: 1)))
        XCTAssertEqual(library.meeting(call.id)?.segments.map(\.text), ["New one", "Old two"])
        finisher.finishChunk(chunks[1], meetingID: call.id, result: .failure(TranscriberError.failed("whisper broke")))
        XCTAssertEqual(library.meeting(call.id)?.segments.map(\.text), ["New one", "Old two"])
        XCTAssertEqual(library.meeting(call.id)?.segments.last?.speaker, .remote("Marek"))
    }

    func testARetranscribeReplacesEveryOldLineEvenWhereChunksOverlap() {
        let call = meeting(seconds: 600)
        let old = TranscriptSegment(start: 32, end: 36, speaker: .me, text: "Old")
        library.update(call.id) { $0.segments = [old]; $0.status = .done }
        var early = chunk(0)
        early.duration = 60
        environment.chunks[call.id] = [early, chunk(1)]
        finisher.retranscribe(call.id)
        let new = { (text: String) in
            Result<TranscriptionPipeline.ChunkResult, Error>.success(.init(
                segments: [TranscriptSegment(start: 33, end: 35, speaker: .me, text: text)], language: nil, speechCount: 1))
        }
        finisher.finishChunk(early, meetingID: call.id, result: new("A"))
        XCTAssertEqual(library.meeting(call.id)?.segments.map(\.text), ["Old", "A"], "chunk 1 covers it too")
        finisher.finishChunk(chunk(1), meetingID: call.id, result: new("B"))
        XCTAssertEqual(library.meeting(call.id)?.segments.map(\.text), ["A", "B"])
    }

    private func audioFolder(_ id: UUID) throws -> URL {
        let folder = library.store.audioDirectory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testALaterSaveDeletesTheAudioWhenTheFinalSaveWasSkippedDeferredOrFailed() async throws {
        environment.keepAudio = false
        environment.autoSummarize = false
        let saver = try XCTUnwrap(library.saver as? FakeSaver)
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        for outcome in [MeetingSaver.Outcome.superseded, .deferred, .failed("disk full")] {
            let call = meeting(seconds: 600)
            let folder = try audioFolder(call.id)
            finisher.transcription.startFinishing(call.id)
            saver.script(outcome)
            finisher.finishIfReady(call.id)
            await settle()
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "\(outcome): not saved yet")
            library.persist(try XCTUnwrap(library.meeting(call.id)), retry: true)
            await settle()
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "\(outcome)")
        }
    }

    func testTheAudioStaysWhenItIsNeededAgainBeforeTheSave() async throws {
        environment.autoSummarize = false
        let saver = try XCTUnwrap(library.saver as? FakeSaver)
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        for retranscribed in [false, true] {
            environment.keepAudio = false
            let call = meeting(seconds: 600)
            let folder = try audioFolder(call.id)
            finisher.transcription.startFinishing(call.id)
            saver.script(.failed("disk full"))
            finisher.finishIfReady(call.id)
            await settle()
            if retranscribed {
                environment.chunks[call.id] = [chunk(0)]
                finisher.retranscribe(call.id)
            } else {
                environment.keepAudio = true
            }
            library.update(call.id) { $0.status = .done }
            await settle()
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), retranscribed ? "retranscribed" : "Keep audio is on")
        }
    }

    private func finishWithAnEditedSummary(autoSummarize: Bool) {
        environment.autoSummarize = autoSummarize
        let call = meeting(seconds: 600)
        library.update(call.id) {
            $0.segments = [TranscriptSegment(start: 0, end: 5, speaker: .me, text: "Hello")]
            $0.summary = MeetingSummary(markdown: "Mine", model: "m" + MeetingSummary.editedSuffix)
        }
        stopped(call.id)
        finisher.finishIfReady(call.id)
        XCTAssertEqual(environment.summarized, [])
        XCTAssertEqual(notifier.posted.map(\.title), ["Call"])
        XCTAssertEqual(notifier.posted.map(\.body), ["Transcript updated. Your edited summary was kept."])
    }

    func testAnEditedSummaryIsReportedKeptWithAutomaticSummariesOn() { finishWithAnEditedSummary(autoSummarize: true) }

    func testAnEditedSummaryIsReportedKeptWithAutomaticSummariesOff() { finishWithAnEditedSummary(autoSummarize: false) }
}
