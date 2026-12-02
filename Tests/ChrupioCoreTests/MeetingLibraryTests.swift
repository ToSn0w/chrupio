import Foundation
@testable import ChrupioCore
import XCTest

@MainActor
final class MeetingLibraryTests: XCTestCase {
    private func make(_ meetings: [Meeting] = []) -> (MeetingLibrary, FakeSaver, FakeLibraryHooks, FakeNotifier) {
        let saver = FakeSaver()
        let library = MeetingLibrary(saver: saver)
        let hooks = FakeLibraryHooks()
        let notifier = FakeNotifier()
        library.hooks = hooks
        library.notifier = notifier
        library.add(meetings)
        return (library, saver, hooks, notifier)
    }

    func testDeferredSaveIsRetriedWhenDueWithTheMeetingAsItIsThen() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        saver.script(.deferred)
        library.update(meeting.id) { $0.title = "v1" }
        await settle()
        XCTAssertTrue(library.pendingSaves.contains(meeting.id))
        // While deferred, later changes don't hit the busy lock again.
        library.update(meeting.id) { $0.title = "v2" }
        XCTAssertEqual(saver.saved.count, 1)
        library.retryDeferredSaves(now: Date().addingTimeInterval(60))
        await settle()
        XCTAssertEqual(saver.saved.last?.title, "v2")
        XCTAssertFalse(library.pendingSaves.contains(meeting.id))
        XCTAssertEqual(hooks.saved.map(\.title), ["v2"])
    }

    func testSaveFailureIsReportedOnceAndClearedBySuccess() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, notifier) = make([meeting])
        saver.script(.failed("disk full"), .failed("disk full"))
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertEqual(library.lastError, "Couldn't save meeting notes: disk full")
        XCTAssertEqual(notifier.posted.count, 1)
        XCTAssertTrue(notifier.posted[0].important)
        XCTAssertTrue(library.persistNow(meeting))
        XCTAssertNil(library.lastError)
    }

    func testMicAudioIsDeletedOnlyAfterItsTextIsSaved() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mic-0000.wav")
        try Data([1]).write(to: url)
        let chunk = AudioChunk(track: .mic, index: 0, url: url, startOffset: 0, duration: 30, rms: 0.1)
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        hooks.keepAudio = false
        library.removeAfterSave(chunk, of: meeting.id)
        saver.script(.failed("disk full"))
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "kept: its text isn't on disk")
        XCTAssertTrue(library.persistNow(meeting))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testFailedDeleteShowsTheMeetingAgain() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        saver.deleteError = CocoaError(.fileWriteNoPermission)
        library.delete(meeting)
        XCTAssertTrue(library.meetings.isEmpty, "gone from the list at once")
        XCTAssertEqual(hooks.removed, [meeting.id])
        let back = await until { library.meetings.count == 1 }
        XCTAssertTrue(back)
        XCTAssertTrue(library.lastError?.hasPrefix("Couldn't delete \"Call\"") == true)
    }

    func testDeleteRunsOffTheMainThreadAndClearsThePhase() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, _) = make([meeting])
        library.phases.send(.summaryStarted, to: meeting.id)
        library.delete(meeting)
        XCTAssertNil(library.phases[meeting.id])
        let deleted = await until { saver.deleted == [meeting.id] }
        XCTAssertTrue(deleted)
        XCTAssertNil(library.lastError)
    }

    func testExternalChangeOfABusyMeetingWaits() async throws {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        var edited = meeting
        edited.title = "Renamed by MCP"
        try saver.store.save(edited)
        hooks.busy = [meeting.id]
        library.reloadExternalChanges()
        XCTAssertEqual(library.meetings.first?.title, "Call")
        hooks.busy = []
        library.reloadExternalChanges()
        XCTAssertEqual(library.meetings.first?.title, "Renamed by MCP")
        XCTAssertEqual(hooks.loaded.map(\.id), [meeting.id])
    }

    func testAnUnreadableFileErrorDoesNotBlameDiskSpace() {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, notifier) = make([meeting])
        let message = MeetingStore.UnreadableFile().localizedDescription
        saver.script(.failed(message))
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertEqual(library.lastError, "Couldn't save meeting notes: \(message)")
        XCTAssertEqual(notifier.posted.map(\.body), ["\(message) Audio is kept."])
    }

    func testASaveThatFinishesAfterADeleteIsNotExportedOrIndexed() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, _, hooks, _) = make([meeting])
        library.persist(meeting)
        library.delete(meeting)
        await settle()
        XCTAssertEqual(hooks.saved, [])
    }

    func testAMeetingRestoredAfterAFailedDeleteIsSavedExportedAndIndexedAgain() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        saver.deleteError = CocoaError(.fileWriteNoPermission)
        library.delete(meeting)
        let saved = await until { hooks.saved == [meeting] }
        XCTAssertTrue(saved)
        XCTAssertEqual(saver.saved, [meeting])
    }

    func testABusyMeetingsMissingFileIsCheckedAgainOnceItIsFree() {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        saver.external = ExternalChanges(known: [meeting.id: Date()])
        hooks.busy = [meeting.id]
        library.reloadExternalChanges()
        XCTAssertEqual(library.meetings, [meeting])
        hooks.busy = []
        library.reloadExternalChanges()
        XCTAssertEqual(library.meetings, [])
    }

    func testABusyMeetingDeletedOutsideChrupioIsWarnedAboutOncePerMeeting() {
        let meeting = Meeting(title: "Call", platform: .meet)
        let other = Meeting(title: "Standup", platform: .zoom)
        let (library, saver, hooks, notifier) = make([meeting, other])
        hooks.busy = [meeting.id, other.id]
        saver.script(.missing, .missing, .missing, .missing)
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertFalse(library.persistNow(meeting))
        XCTAssertFalse(library.persistNow(other))
        let body = "This meeting was deleted outside Chrupio. It will disappear once recording and processing finish."
        XCTAssertEqual(notifier.posted.map(\.title), ["Call", "Standup"])
        XCTAssertEqual(notifier.posted.map(\.body), [body, body])
        XCTAssertEqual(library.meetings.count, 2)
    }

    func testARenameAfterAnOutsideEditWasLoadedIsKept() throws {
        let saver = MeetingSaver(store: MeetingStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("library-\(UUID())")))
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        let library = MeetingLibrary(saver: saver)
        let meeting = Meeting(title: "Call", platform: .meet)
        library.add([meeting])
        XCTAssertTrue(library.persistNow(meeting))
        var disk = try saver.store.load(meeting.id)
        disk.title = "Named elsewhere"
        try saver.store.save(disk)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)],
                                              ofItemAtPath: saver.store.directory(for: meeting.id).appendingPathComponent("meeting.json").path)
        XCTAssertTrue(library.persistNow(meeting))
        XCTAssertEqual(library.meeting(meeting.id)?.title, "Named elsewhere")
        library.meetings[0].title = "Renamed here"
        XCTAssertTrue(library.persistNow(library.meetings[0]))
        XCTAssertEqual(try saver.store.load(meeting.id).title, "Renamed here")
    }

    func testAReloadKeepsChangesWhoseSaveDidNotSucceed() async throws {
        for outcome in [MeetingSaver.Outcome.deferred, .missing, .failed("disk full")] {
            let meeting = Meeting(title: "Call", platform: .meet)
            let (library, saver, _, _) = make([meeting])
            defer { try? FileManager.default.removeItem(at: saver.store.root) }
            var outside = meeting
            outside.title = "Outside"
            try saver.store.save(outside)
            saver.script(outcome)
            library.update(meeting.id) { $0.typedNotes = "mine" }
            // The result hasn't reached main yet.
            library.reloadExternalChanges()
            XCTAssertEqual(library.meeting(meeting.id)?.typedNotes, "mine", "\(outcome), waiting for main")
            await settle()
            library.reloadExternalChanges()
            XCTAssertEqual(library.meeting(meeting.id)?.typedNotes, "mine", "\(outcome)")
        }
    }

    func testAnUnreadableMeetingsFolderDoesNotLookLikeEveryMeetingWasDeleted() throws {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, _) = make([meeting])
        saver.external = ExternalChanges(known: [meeting.id: Date()])
        try FileManager.default.removeItem(at: saver.store.root)
        library.reloadExternalChanges()
        XCTAssertEqual(library.meetings, [meeting])
    }

    func testAChangeMadeWhileASaveIsRetriedIsSavedOnce() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, _) = make([meeting])
        saver.script(.deferred)
        library.update(meeting.id) { $0.title = "v1" }
        await settle()
        library.retryDeferredSaves(now: .distantFuture)
        // v1 is written, but its result hasn't reached main, so this change isn't sent.
        library.update(meeting.id) { $0.title = "v2" }
        await settle()
        XCTAssertEqual(saver.saved.map(\.title), ["v1", "v1", "v2"])
        XCTAssertFalse(library.pendingSaves.contains(meeting.id))
    }

    func testQuittingRetriesDeferredSavesUntilTheySucceedAndOthersOnce() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, _) = make([meeting])
        saver.script(.deferred, .deferred, .deferred)
        library.update(meeting.id) { $0.title = "v1" }
        // Still waiting for main, and later changes aren't sent while the save is pending.
        await library.finishSaves()
        XCTAssertEqual(saver.saved.count, 4, "tried until it succeeded, without the 5 s wait")
        XCTAssertFalse(library.pendingSaves.contains(meeting.id))

        // A failure that won't go away gets one more try, but doesn't hold up the quit.
        saver.script(.failed("disk full"), .failed("disk full"))
        XCTAssertFalse(library.persistNow(meeting))
        await library.finishSaves()
        XCTAssertEqual(saver.saved.count, 6)
    }

    func testQuittingWaitsForAChangeMadeDuringARetry() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, _, _) = make([meeting])
        // v1, its retry, then Task 4's extra save of v2, which finds the lock busy.
        saver.script(.deferred, .saved(merged: nil), .deferred)
        library.update(meeting.id) { $0.title = "v1" }
        await settle()
        library.retryDeferredSaves(now: .distantFuture)
        library.update(meeting.id) { $0.title = "v2" }
        await library.finishSaves()
        XCTAssertEqual(saver.saved.map(\.title), ["v1", "v1", "v2", "v2"])
        XCTAssertFalse(library.pendingSaves.contains(meeting.id))
    }

    func testTheIndexIsRemovedAgainOnceTheFolderIsDeleted() async {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, _, hooks, _) = make([meeting])
        library.delete(meeting)
        let again = await until { hooks.removed == [meeting.id, meeting.id] }
        XCTAssertTrue(again)
    }

    func testAnOutsideEditDoesNotBringBackAMeetingBeingDeleted() throws {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        try saver.store.save(meeting)
        library.delete(meeting)
        // The delete's result can't reach main before this.
        library.reloadExternalChanges()
        XCTAssertEqual(library.meetings, [])
        XCTAssertEqual(hooks.loaded, [])
    }

    func testAMeetingDeletedByAnotherProgramLeavesTheIndexButKeepsItsNote() throws {
        let meeting = Meeting(title: "Call", platform: .meet)
        let (library, saver, hooks, _) = make([meeting])
        defer { try? FileManager.default.removeItem(at: saver.store.root) }
        try FileManager.default.createDirectory(at: saver.store.root, withIntermediateDirectories: true)
        saver.external = ExternalChanges(known: [meeting.id: Date()])
        library.reloadExternalChanges()
        XCTAssertEqual(hooks.removedExternally, [meeting.id])
        XCTAssertEqual(hooks.removed, [])
    }
}
