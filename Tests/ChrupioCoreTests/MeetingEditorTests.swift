import Foundation
@testable import ChrupioCore
import XCTest

@MainActor
final class FakeEditorEnvironment: MeetingEditorEnvironment {
    var busy: Set<UUID> = []
    private(set) var learned: [MeetingEdit] = []
    private(set) var deleted: [UUID] = []
    func isBusy(_ id: UUID) -> Bool { busy.contains(id) }
    func canonicalName(_ name: String) -> String { name == "ann" ? "Ann Smith" : name }
    func learnAssignment(_ edit: MeetingEdit, before: Meeting) { learned.append(edit) }
    func delete(_ meeting: Meeting) { deleted.append(meeting.id) }
}

@MainActor
final class MeetingEditorTests: XCTestCase {
    private var saver: FakeSaver!
    private var library: MeetingLibrary!
    private var summaryEnvironment: FakeSummaryEnvironment!
    private var environment: FakeEditorEnvironment!
    private var finisher: TranscriptFinisher!
    private var editor: MeetingEditor!

    override func setUp() async throws {
        saver = FakeSaver()
        library = MeetingLibrary(saver: saver)
        summaryEnvironment = FakeSummaryEnvironment()
        let summaries = SummaryScheduler(library: library)
        summaries.environment = summaryEnvironment
        finisher = TranscriptFinisher(library: library,
                                      transcription: TranscriptionScheduler(engines: NoEngines(), makeTranscriber: { Transcriber(model: WhisperModel.all[1]) }),
                                      diarization: DiarizationScheduler { _ in Diarization(turns: [], centroids: [:]) })
        environment = FakeEditorEnvironment()
        editor = MeetingEditor(library: library, summaries: summaries, finisher: finisher)
        editor.environment = environment
    }

    private func meeting() -> Meeting {
        let start = Date().addingTimeInterval(-3_600)
        let meeting = Meeting(title: "Call", platform: .meet, startedAt: start, endedAt: start.addingTimeInterval(600),
                              segments: (0..<5).map { TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 5, speaker: .remote("Speaker 1"), text: "Line \($0)") },
                              status: .done)
        library.add([meeting])
        return meeting
    }

    func testNamingASpeakerSavesLearnsAndRewritesTheSummary() async throws {
        let call = meeting()
        let message = try editor.apply(.assignSpeaker(speaker: "Speaker 1", name: "ann"), to: call.id)
        XCTAssertTrue(message.hasSuffix("Rewriting the summary."))
        XCTAssertEqual(saver.saved.last?.id, call.id, "saved at once")
        XCTAssertEqual(environment.learned, [.assignSpeaker(speaker: "Speaker 1", name: "Ann Smith")])
        let rewritten = await until { self.summaryEnvironment.summarizer.callCount == 1 }
        XCTAssertTrue(rewritten)
    }

    func testNamingASpeakerKeepsAnEditedSummaryAndSwapsTheLabelInIt() async throws {
        let call = meeting()
        library.update(call.id) { $0.summary = MeetingSummary(markdown: "## Summary\nMy words about Speaker 1.\n\n## Action items\n- [ ] Speaker 1: send it", model: "haiku, edited") }
        let message = try editor.apply(.assignSpeaker(speaker: "Speaker 1", name: "ann"), to: call.id)
        await settle()
        XCTAssertEqual(summaryEnvironment.summarizer.callCount, 0, "an edited summary is not regenerated")
        XCTAssertTrue(message.hasSuffix("The edited summary was kept; the name was changed in its text."), message)
        let kept = library.meeting(call.id)?.summary
        XCTAssertEqual(kept?.markdown, "## Summary\nMy words about Ann Smith.\n\n## Action items\n- [ ] Ann Smith: send it")
        XCTAssertEqual(kept?.model, "haiku, edited")
    }

    func testNamingWhileDiarizingWaitsForTheLines() throws {
        let call = meeting()
        library.phases.send(.diarizationStarted, to: call.id)
        let message = try editor.apply(.assignSpeaker(speaker: "Speaker 1", name: "ann"), to: call.id)
        XCTAssertTrue(message.contains("will be named Ann Smith when it is done"))
        XCTAssertTrue(environment.learned.isEmpty)
        XCTAssertTrue(saver.saved.isEmpty)
    }

    func testRemoteEditOfAnUnknownMeetingIs404() {
        let response = editor.applyRemoteEdit(LocalAPI.EditRequest(id: UUID(), edit: .rename(title: "X")))
        XCTAssertEqual(response.status, 404)
    }

    func testBusyMeetingsAreNotMerged() {
        let first = meeting(), second = meeting()
        environment.busy = [second.id]
        editor.merge(first.id, into: second.id)
        XCTAssertTrue(environment.deleted.isEmpty)
        XCTAssertEqual(library.lastError, "Couldn't merge \"Call\": a meeting is still being processed.")
    }

    private func writeChunk(_ id: UUID, in store: MeetingStore) throws {
        let folder = store.audioDirectory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("mic-0001.wav")
        try Data(id.uuidString.utf8).write(to: url)
        let chunk = AudioChunk(track: .mic, index: 1, url: url, startOffset: 0, duration: 30, rms: 0.1)
        try JSONEncoder().encode(chunk).write(to: folder.appendingPathComponent("mic-0001.json"))
    }

    /// Two saved meetings with one chunk each. The target starts later, so its sidecar changes in a merge.
    private func mergePair() throws -> (source: Meeting, target: Meeting) {
        let source = meeting()
        var target = meeting()
        target.startedAt = source.startedAt.addingTimeInterval(60)
        library.meetings[try XCTUnwrap(library.index(of: target.id))] = target
        for call in [source, target] {
            try saver.store.save(call)
            try writeChunk(call.id, in: saver.store)
        }
        saver.external = ExternalChanges(known: saver.store.modificationDates())
        return (source, target)
    }

    private func audio(_ id: UUID) throws -> [String: Data] {
        let folder = saver.store.audioDirectory(for: id)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: folder.appendingPathComponent($0))) })
    }

    private nonisolated func changeOutside(_ id: UUID, in store: MeetingStore) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)],
                                              ofItemAtPath: store.directory(for: id).appendingPathComponent("meeting.json").path)
    }

    func testAMergeThatCannotBeSavedChangesNothing() throws {
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        for outcome in [MeetingSaver.Outcome.deferred, .missing, .superseded, .failed("disk full")] {
            let (source, target) = try mergePair()
            let before = (try audio(source.id), try audio(target.id))
            saver.script(.saved(merged: nil), .saved(merged: nil), outcome)
            editor.merge(source.id, into: target.id)
            XCTAssertEqual(environment.deleted, [], "\(outcome)")
            XCTAssertEqual(library.meeting(target.id), target, "\(outcome)")
            XCTAssertEqual(try audio(source.id), before.0, "\(outcome)")
            XCTAssertEqual(try audio(target.id), before.1, "\(outcome)")
            XCTAssertEqual(library.lastError, "Couldn't merge \"Call\": the combined meeting could not be saved.")
            if outcome == .deferred {
                library.retryDeferredSaves(now: .distantFuture)
                XCTAssertEqual(saver.saved.last, target, "the retry saves the old target")
            }
        }
    }

    func testAMergeIsRefusedWhenAnythingIsUnclear() throws {
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        for reason in ["the meetings could not be saved first.", "one of them has an edited summary.",
                       "some audio can't be checked.", "a meeting changed during the merge. Try again."] {
            let (source, target) = try mergePair()
            switch reason {
            case "the meetings could not be saved first.":
                saver.script(.deferred)
                XCTAssertFalse(library.persistNow(target))
            case "one of them has an edited summary.":
                // Set directly: `update` would also start a save.
                library.meetings[try XCTUnwrap(library.index(of: source.id))].summary =
                    MeetingSummary(markdown: "Mine", model: "m" + MeetingSummary.editedSuffix)
            case "some audio can't be checked.":
                try Data([1]).write(to: saver.store.audioDirectory(for: source.id).appendingPathComponent("system-0001.wav"))
            default:
                saver.onSaveNow = { [saver] in try? self.changeOutside(target.id, in: saver!.store) }
            }
            let before = (try audio(source.id), try audio(target.id))
            editor.merge(source.id, into: target.id)
            XCTAssertEqual(environment.deleted, [], reason)
            XCTAssertEqual(library.lastError, "Couldn't merge \"Call\": \(reason)")
            XCTAssertEqual(try audio(source.id), before.0, reason)
            XCTAssertEqual(try audio(target.id), before.1, reason)
        }
    }

    func testASourceChangedWhileTheMergeIsSavedIsKept() throws {
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        let (source, target) = try mergePair()
        saver.onSaveNow = { [saver] in
            // The third save is the combined meeting.
            if saver!.saved.count == 2 { try? self.changeOutside(source.id, in: saver!.store) }
        }
        editor.merge(source.id, into: target.id)
        XCTAssertEqual(environment.deleted, [])
        XCTAssertEqual(library.lastError, "Couldn't merge \"Call\": it changed during the merge, so both meetings were kept.")
        XCTAssertEqual(try audio(source.id).count, 2)
        XCTAssertEqual(try audio(target.id).count, 4, "the combined meeting has its audio too")
    }

    func testAMergeIncludesOutsideEditsAndCopiesTheAudio() throws {
        let store = MeetingStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("editor-\(UUID())"))
        defer { try? FileManager.default.removeItem(at: store.root) }
        let source = meeting(), target = meeting()
        library = MeetingLibrary(saver: MeetingSaver(store: store))
        library.add([source, target])
        editor = MeetingEditor(library: library, summaries: SummaryScheduler(library: library), finisher: finisher)
        editor.environment = environment
        for (call, text) in [(source, "From source"), (target, "From target")] {
            XCTAssertTrue(library.persistNow(call))
            try writeChunk(call.id, in: store)
            var disk = try store.load(call.id)
            disk.notes = [MeetingNote(author: "Claude", text: text)]
            try store.save(disk)
            try changeOutside(call.id, in: store)
        }
        editor.merge(source.id, into: target.id)
        XCTAssertNil(library.lastError)
        XCTAssertEqual(environment.deleted, [source.id])
        XCTAssertEqual(Set(try store.load(target.id).notes?.map(\.text) ?? []), ["From source", "From target"])
        let copied = try AudioChunkScanner.accountedChunks(in: store.audioDirectory(for: target.id))
        XCTAssertEqual(try Set(copied.map { try Data(contentsOf: $0.url) }), [Data(source.id.uuidString.utf8), Data(target.id.uuidString.utf8)])
        XCTAssertEqual(AudioChunkScanner.chunks(in: store.audioDirectory(for: source.id)).count, 1, "copied; only the delete removes it")
    }

    func testTypedNotesAndTitleAreTrimmed() {
        let call = meeting()
        editor.rename(call.id, to: "  Planning ")
        editor.setTypedNotes(call.id, "   ")
        XCTAssertEqual(library.meeting(call.id)?.title, "Planning")
        XCTAssertNil(library.meeting(call.id)?.typedNotes)
    }

    func testAWarningAndASummaryFailureAreDismissedSeparately() {
        let call = meeting()
        library.update(call.id) { $0.error = "Audio warning"; $0.summaryError = "Summary failed" }
        XCTAssertEqual(library.meeting(call.id)?.separateSummaryError, "Summary failed")
        editor.dismissError(call.id)
        XCTAssertNil(library.meeting(call.id)?.error)
        XCTAssertEqual(library.meeting(call.id)?.separateSummaryError, "Summary failed")
        editor.dismissSummaryError(call.id)
        XCTAssertNil(library.meeting(call.id)?.summaryError)

        library.update(call.id) { $0.error = "Summary failed"; $0.summaryError = "Summary failed" }
        XCTAssertNil(library.meeting(call.id)?.separateSummaryError, "already shown as the error")
        editor.dismissError(call.id)
        XCTAssertNil(library.meeting(call.id)?.summaryError)
    }
}

private struct NoEngines: SpeechEngines {
    func whisper(_ wav: URL, transcriber: Transcriber) async throws -> Transcription { throw CocoaError(.featureUnsupported) }
    func parakeet(_ wav: URL, language: String?, chunk: AudioChunk, vocabulary: [String], aliases: [String: [String]]) async throws -> Transcription {
        throw CocoaError(.featureUnsupported)
    }
    func removeEcho(_ chunk: AudioChunk) async -> URL? { nil }
}
