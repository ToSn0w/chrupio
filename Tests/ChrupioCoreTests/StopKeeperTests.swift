import Foundation
@testable import ChrupioCore
import XCTest

/// Keeps what was saved. Writes can be held or made to fail.
private final class FakeStopWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [StopBlocks.Saved?] = []
    private var failing = false
    /// While set, every write waits for one signal. Set it before the first write.
    var gate: DispatchSemaphore?
    var saved: [StopBlocks.Saved?] { lock.withLock { stored } }
    func fail(_ value: Bool) { lock.withLock { failing = value } }

    func write(_ saved: StopBlocks.Saved?) throws {
        gate?.wait()
        try lock.withLock {
            if failing { throw CocoaError(.fileWriteOutOfSpace) }
            stored.append(saved)
        }
    }
}

@MainActor
final class StopKeeperTests: XCTestCase {
    private var library: MeetingLibrary!
    private var environment: FakeRecordingEnvironment!
    private var notifier: FakeNotifier!
    private var controller: RecordingController!
    private var writer: FakeStopWriter!

    private let meet = MeetingCandidate(key: "chrome-tab:7#100", platform: .meet, title: "Standup",
                                        url: "https://meet.google.com/abc-defg-hij")
    private let teams = MeetingCandidate(key: "chrome-tab:8#100", platform: .teams)
    private let appsOpen = ClosedApps(browsers: false, zoom: false)

    override func setUp() async throws {
        library = MeetingLibrary(saver: FakeSaver())
        environment = FakeRecordingEnvironment()
        notifier = FakeNotifier()
        writer = FakeStopWriter()
        controller = RecordingController(library: library, sleepHold: FakeSleepHold(), limits: RecordingLimits(silence: 60, maximum: 3_600))
        controller.environment = environment
        controller.notifier = notifier
    }

    private func makeKeeper(saveWait: TimeInterval) -> StopKeeper {
        let writer = writer!
        let keeper = StopKeeper(saveWait: saveWait) { try writer.write($0) }
        keeper.notifier = notifier
        return keeper
    }

    private func startAndWait(_ call: MeetingCandidate, manual: Bool = false) async throws -> UUID {
        let id = try XCTUnwrap(controller.start(call, manual: manual))
        await controller.startTasks[id]?.value
        return id
    }

    func testStopBlocksAtOnceThenWaitsForTheSave() async throws {
        let gate = DispatchSemaphore(value: 0)
        writer.gate = gate
        let keeper = makeKeeper(saveWait: 30)
        let id = try await startAndWait(meet)
        let pressed = Date().addingTimeInterval(-2)
        keeper.stop(controller, meeting: library.meeting(id), visible: [meet, teams], now: pressed)
        XCTAssertTrue(keeper.isActive)
        XCTAssertEqual(keeper.blocks.match(meet), .same, "blocked before the save")
        XCTAssertEqual(keeper.blocks.match(teams), .same, "every open call is blocked")
        XCTAssertTrue(keeper.isStopping(controller))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.recording?.meetingID, id, "the recorder waits for the save")
        gate.signal()
        let stopped = await until { self.controller.recording == nil }
        XCTAssertTrue(stopped)
        XCTAssertEqual(writer.saved.count, 1)
        XCTAssertFalse(keeper.isStopping(controller))
        await controller.stopAndWait()
        XCTAssertEqual(environment.recorders[0].stoppedAt, pressed, "the meeting ends when Stop was pressed")
        XCTAssertFalse(notifier.titles.contains("Stop isn't saved yet"))
    }

    func testASlowSaveStopsAnywayAndWarns() async throws {
        let gate = DispatchSemaphore(value: 0)
        writer.gate = gate
        let keeper = makeKeeper(saveWait: 0.05)
        let id = try await startAndWait(meet)
        keeper.stop(controller, meeting: library.meeting(id), visible: [meet])
        let stopped = await until { self.controller.recording == nil }
        XCTAssertTrue(stopped)
        XCTAssertTrue(writer.saved.isEmpty, "still being written")
        XCTAssertEqual(notifier.posted.filter { $0.title == "Stop isn't saved yet" && $0.important }.count, 1)
        gate.signal()
        let removed = await until { self.notifier.removed.contains("stop-not-saved") }
        XCTAssertTrue(removed)
        XCTAssertEqual(writer.saved.count, 1)
    }

    func testAFailedSaveStillStopsWarnsAndIsRetried() async throws {
        writer.fail(true)
        let keeper = makeKeeper(saveWait: 30)
        let id = try await startAndWait(meet)
        keeper.stop(controller, meeting: library.meeting(id), visible: [meet])
        let stopped = await until { self.controller.recording == nil }
        XCTAssertTrue(stopped, "a failure doesn't use up the whole wait")
        XCTAssertEqual(keeper.blocks.match(meet), .same)
        keeper.tick(candidates: [], now: Date(), uptime: 2) { self.appsOpen }
        await keeper.waitForSave()
        XCTAssertEqual(notifier.titles.filter { $0 == "Stop isn't saved yet" }.count, 1, "one warning, not one per try")
        XCTAssertFalse(notifier.removed.contains("stop-not-saved"))
        writer.fail(false)
        keeper.tick(candidates: [], now: Date(), uptime: 4) { self.appsOpen }
        let removed = await until { self.notifier.removed.contains("stop-not-saved") }
        XCTAssertTrue(removed)
        XCTAssertEqual(writer.saved, [keeper.blocks.saved])
    }

    func testTheNewestStateIsSavedLast() async throws {
        let gate = DispatchSemaphore(value: 0)
        writer.gate = gate
        let keeper = makeKeeper(saveWait: 0.05)
        let first = try await startAndWait(meet)
        keeper.stop(controller, meeting: library.meeting(first), visible: [meet])
        var stopped = await until { self.controller.recording == nil }
        XCTAssertTrue(stopped)
        let second = try await startAndWait(teams, manual: true)
        keeper.stop(controller, meeting: library.meeting(second), visible: [teams])
        stopped = await until { self.controller.recording == nil }
        XCTAssertTrue(stopped)
        XCTAssertTrue(writer.saved.isEmpty, "the first write is still stuck")
        gate.signal()
        gate.signal()
        let saved = await until { self.writer.saved.count == 2 }
        XCTAssertTrue(saved)
        XCTAssertEqual(writer.saved.last??.targets.count, 2)
    }

    func testAnOldStopNeverStopsALaterRecording() async throws {
        let gate = DispatchSemaphore(value: 0)
        writer.gate = gate
        let keeper = makeKeeper(saveWait: 30)
        let first = try await startAndWait(meet)
        let pressed = Date().addingTimeInterval(-2)
        keeper.stop(controller, meeting: library.meeting(first), visible: [meet], now: pressed)
        keeper.stop(controller, meeting: library.meeting(first), visible: [meet, teams]) // Pressed again.
        XCTAssertEqual(keeper.blocks.saved?.lastStop, pressed)
        controller.stop() // The Mac goes to sleep during the wait.
        let second = try await startAndWait(meet, manual: true)
        XCTAssertFalse(keeper.isStopping(controller))
        gate.signal()
        await keeper.waitForSave()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.recording?.meetingID, second)
        XCTAssertEqual(writer.saved.count, 1)
    }

    func testStopDuringAStartStaysPending() async throws {
        let gate = DispatchSemaphore(value: 0)
        environment.startGate = gate
        let keeper = makeKeeper(saveWait: 30)
        let id = try XCTUnwrap(controller.start(meet, manual: true))
        XCTAssertFalse(controller.isStopPending)
        keeper.stop(controller, meeting: library.meeting(id), visible: [meet])
        let pending = await until { self.controller.isStopPending }
        XCTAssertTrue(pending)
        XCTAssertTrue(keeper.isStopping(controller))
        gate.signal()
        await controller.startTasks[id]?.value
        XCTAssertNil(controller.recording)
        XCTAssertFalse(controller.isStopPending)
        XCTAssertFalse(keeper.isStopping(controller))
        XCTAssertEqual(keeper.blocks.match(meet), .same)
    }

    func testALimitStopAddsOneBlockAndOneNotification() async throws {
        let gate = DispatchSemaphore(value: 0)
        writer.gate = gate
        let keeper = makeKeeper(saveWait: 30)
        let id = try await startAndWait(meet)
        environment.recorders[0].systemPeakLevel = 0.3
        let controller = controller!, library = library!
        controller.limitStop = { [meet] in keeper.stop(controller, meeting: library.meeting(id), visible: [meet]) }
        XCTAssertTrue(controller.tick(now: Date().addingTimeInterval(120)))
        XCTAssertEqual(keeper.blocks.match(meet), .same)
        XCTAssertEqual(controller.recording?.meetingID, id, "it waits for the save too")
        XCTAssertFalse(controller.tick(now: Date().addingTimeInterval(122)))
        XCTAssertEqual(notifier.titles.filter { $0 == "Recording stopped" }.count, 1)
        gate.signal()
        let stopped = await until { controller.recording == nil }
        XCTAssertTrue(stopped)
        controller.limitStop = nil
    }

    func testTheRecordedCallIsIncludedEvenWhenMissing() {
        let meeting = Meeting(title: "Standup", platform: .meet, url: "https://meet.google.com/abc-defg-hij")
        var calls = StopKeeper.calls(recordedKey: "chrome-tab:7#100", meeting: meeting, visible: [teams])
        XCTAssertEqual(calls.map(\.key), ["chrome-tab:8#100", "chrome-tab:7#100"])
        XCTAssertEqual(calls.last?.meetCode, "abc-defg-hij")

        // The open tab has the newest details. The meeting's link is used only when the tab has none.
        calls = StopKeeper.calls(recordedKey: "chrome-tab:7#100", meeting: meeting,
                                 visible: [MeetingCandidate(key: "chrome-tab:7#100", platform: .meet)])
        XCTAssertEqual(calls.map(\.meetCode), ["abc-defg-hij"])

        XCTAssertEqual(StopKeeper.calls(recordedKey: nil, meeting: meeting, visible: [teams]), [teams])
        calls = StopKeeper.calls(recordedKey: "chrome-tab:7#100", meeting: nil, visible: [])
        XCTAssertEqual(calls.map(\.platform), [.other], "unclear")
    }

    func testLoadingKeepsCurrentBlocksAndDropsOldOnes() async throws {
        var blocks = StopBlocks()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        blocks.stop([meet], now: t0)
        let keeper = makeKeeper(saveWait: 1)
        keeper.load(.blocks(blocks.saved), now: t0 + 3_600)
        XCTAssertTrue(keeper.isActive)
        XCTAssertEqual(keeper.blocks.match(meet), .same)
        XCTAssertTrue(writer.saved.isEmpty)

        let late = makeKeeper(saveWait: 1)
        late.load(.blocks(blocks.saved), now: t0 + 12 * 3_600)
        XCTAssertFalse(late.isActive)
        await late.waitForSave()
        XCTAssertEqual(writer.saved, [nil], "the old code is removed from disk")
    }

    func testADamagedFileWarnsOnceAndBlocksNothing() async {
        let keeper = makeKeeper(saveWait: 1)
        keeper.load(.damaged)
        XCTAssertFalse(keeper.isActive)
        XCTAssertNil(keeper.blocks.saved)
        XCTAssertEqual(notifier.titles, ["Stopped calls were lost"])
        XCTAssertEqual(notifier.posted.first?.important, true)
        await keeper.waitForSave()
        XCTAssertEqual(writer.saved, [nil], "so the next launch doesn't warn again")
    }

    func testTheTickEndsBlocksAndSavesThat() async throws {
        let keeper = makeKeeper(saveWait: 1)
        var checks = 0
        keeper.tick(candidates: [], now: Date(), uptime: 0) { checks += 1; return self.appsOpen }
        XCTAssertEqual(checks, 0, "apps are listed only while something is blocked")
        var blocks = StopBlocks()
        blocks.stop([meet], now: Date())
        keeper.load(.blocks(blocks.saved))
        for uptime in stride(from: 0.0, through: 600, by: 2) {
            keeper.tick(candidates: [], now: Date(), uptime: uptime) { ClosedApps(browsers: true, zoom: false) }
        }
        XCTAssertFalse(keeper.isActive)
        await keeper.waitForSave()
        XCTAssertEqual(writer.saved, [nil])
    }

    func testTheMenuSaysWhyTheFirstBlockedCallIsNotRecorded() {
        let keeper = makeKeeper(saveWait: 1)
        XCTAssertNil(keeper.note(autoRecord: true, isRecording: false))
        var blocks = StopBlocks()
        blocks.stop([meet, teams], now: Date())
        keeper.load(.blocks(blocks.saved)) // Reopened, so only the Meet code can prove it's the same call.
        func tick(_ calls: [MeetingCandidate]) {
            keeper.tick(candidates: calls, now: Date(), uptime: 0) { self.appsOpen }
        }
        let same = "Not recording this call because it was stopped. Press Start to record."
        let unclear = "Not recording because this might be the call you stopped. Press Start to record."
        let allowed = MeetingCandidate(key: "chrome-tab:1#1", platform: .slack)
        tick([allowed, meet, teams])
        XCTAssertEqual(keeper.note(autoRecord: true, isRecording: false), same)
        tick([teams, meet])
        XCTAssertEqual(keeper.note(autoRecord: true, isRecording: false), unclear)
        XCTAssertNil(keeper.note(autoRecord: false, isRecording: false))
        XCTAssertNil(keeper.note(autoRecord: true, isRecording: true))
        tick([allowed])
        XCTAssertNil(keeper.note(autoRecord: true, isRecording: false))
        XCTAssertTrue(keeper.isActive, "Stop still active stays, with no call open")
    }
}
