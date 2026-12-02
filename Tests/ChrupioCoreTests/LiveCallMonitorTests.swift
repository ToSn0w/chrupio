import Foundation
@testable import ChrupioCore
import XCTest

@MainActor
final class LiveCallMonitorTests: XCTestCase {
    private var library: MeetingLibrary!
    private var environment: FakeRecordingEnvironment!
    private var recorder: RecordingController!
    private var monitor: LiveCallMonitor!

    override func setUp() async throws {
        library = MeetingLibrary(saver: FakeSaver())
        environment = FakeRecordingEnvironment()
        recorder = RecordingController(library: library, sleepHold: FakeSleepHold(), limits: RecordingLimits(silence: 60, maximum: 3_600))
        recorder.environment = environment
        monitor = LiveCallMonitor(library: library, recorder: recorder)
        monitor.selfNames = { ["Łukasz"] }
    }

    private let key = BrowserMeetingTracker.key(tabId: 3, callId: 100)

    private func event(speakers: [String]? = nil, participants: [String]? = nil, title: String? = nil, at now: Date) -> ExtensionEvent {
        ExtensionEvent(type: .meeting, platform: .meet, tabId: 3, callId: 100, title: title, inMeeting: true,
                       participants: participants, activeSpeakers: speakers, ts: now.timeIntervalSince1970 * 1000)
    }

    func testExtensionContactAndVersion() {
        XCTAssertFalse(monitor.isExtensionConnected())
        let now = Date()
        monitor.hello("0.3.0", now: now)
        XCTAssertEqual(monitor.extensionVersion, "0.3.0")
        XCTAssertTrue(monitor.isExtensionConnected(now: now.addingTimeInterval(60)))
        XCTAssertFalse(monitor.isExtensionConnected(now: now.addingTimeInterval(120)))
    }

    func testSpeakersOfTheRecordedTabBecomeEventsWhenSomeoneElseTalks() throws {
        let start = Date()
        let id = try XCTUnwrap(recorder.start(MeetingCandidate(key: key, platform: .meet, title: "Standup"), manual: false))
        monitor.handle(event(speakers: ["Ann"], at: start.addingTimeInterval(1)), now: start.addingTimeInterval(1))
        monitor.handle(event(speakers: ["Ann"], at: start.addingTimeInterval(2)), now: start.addingTimeInterval(2))
        XCTAssertEqual(library.meeting(id)?.speakerEvents.count, 0, "one run while the same people talk")
        monitor.handle(event(speakers: ["Bob"], at: start.addingTimeInterval(3)), now: start.addingTimeInterval(3))
        XCTAssertEqual(library.meeting(id)?.speakerEvents.map(\.names), [["Ann"]])
        // Another tab's speakers are not this meeting's.
        monitor.handle(ExtensionEvent(type: .meeting, platform: .meet, tabId: 9, inMeeting: true, activeSpeakers: ["Eve"]), now: start.addingTimeInterval(4))
        XCTAssertEqual(library.meeting(id)?.speakerEvents.count, 1)
    }

    func testTickTakesAttendeesAndTitleAndClosesTheOpenRun() throws {
        let now = Date()
        let id = try XCTUnwrap(recorder.start(MeetingCandidate(key: key, platform: .meet, title: nil), manual: false))
        monitor.handle(event(speakers: ["Ann"], participants: ["Ann", "Bob", "Łukasz"], title: "Planning", at: now), now: now)
        monitor.tick(now: now.addingTimeInterval(2))
        let meeting = try XCTUnwrap(library.meeting(id))
        XCTAssertEqual(meeting.title, "Planning")
        XCTAssertEqual(Set(meeting.attendees), ["Ann", "Bob"], "the user is not an attendee")
        XCTAssertEqual(meeting.speakerEvents.map(\.names), [["Ann"]], "saved with who is talking up to now")
    }

    func testHandOverRetargetsTheRecordingAndNamesTheMeeting() throws {
        let id = try XCTUnwrap(recorder.start(MeetingCandidate(key: "app:chrome", platform: .other, title: "Chrome"), manual: false))
        monitor.handOver(to: MeetingCandidate(key: key, platform: .meet, title: "Design review"))
        XCTAssertEqual(recorder.recording?.sourceKey, key)
        XCTAssertEqual(recorder.recording?.candidateKey, key)
        XCTAssertEqual(library.meeting(id)?.platform, .meet)
        XCTAssertEqual(library.meeting(id)?.title, "Design review")
    }

    // MARK: Speaker names stop arriving

    private func state(speakers: [String]? = nil, limited: Bool? = nil, platform: Platform = .meet, at now: Date) -> ExtensionEvent {
        ExtensionEvent(type: .meeting, platform: platform, tabId: 3, callId: 100, inMeeting: true, activeSpeakers: speakers,
                       ts: now.timeIntervalSince1970 * 1000, limitedView: limited)
    }

    private func startCall(platform: Platform = .meet) throws -> (FakeNotifier, Date) {
        let notifier = FakeNotifier()
        monitor.notifier = notifier
        _ = try XCTUnwrap(recorder.start(MeetingCandidate(key: key, platform: platform, title: "Standup"), manual: false))
        return (notifier, Date())
    }

    func testLimitedViewIsReadFromTheEventAndMissingMeansFalse() throws {
        let body = #"{"type":"meeting","platform":"slack","tabId":3,"limitedView":true}"#
        XCTAssertEqual(try JSONDecoder().decode(ExtensionEvent.self, from: Data(body.utf8)).limitedView, true)
        let old = #"{"type":"meeting","platform":"slack","tabId":3}"#
        XCTAssertNil(try JSONDecoder().decode(ExtensionEvent.self, from: Data(old.utf8)).limitedView)
        var watch = SpeakerNamesWatch()
        watch.record(limitedView: false, hasSpeakers: false, now: Date())
        XCTAssertNil(watch.limitedSince, "an extension that never sends the flag is not limited")
    }

    func testALimitedViewForAMinuteNotifiesOncePerCall() throws {
        let (notifier, start) = try startCall(platform: .slack)
        for second in stride(from: 0.0, through: 58, by: 2) {
            monitor.handle(state(limited: true, platform: .slack, at: start.addingTimeInterval(second)), now: start.addingTimeInterval(second))
            monitor.tick(now: start.addingTimeInterval(second))
        }
        XCTAssertFalse(notifier.titles.contains(SpeakerNamesWatch.title), "under a minute says nothing")
        monitor.handle(state(limited: true, platform: .slack, at: start.addingTimeInterval(60)), now: start.addingTimeInterval(60))
        monitor.tick(now: start.addingTimeInterval(60))
        let posted = try XCTUnwrap(notifier.posted.first { $0.title == "Speaker names stopped arriving" })
        XCTAssertEqual(posted.body, "Reopen the huddle window in Slack to get names again. The recording continues.")
        XCTAssertFalse(posted.important, "it follows the user's Notifications setting")
        for second in stride(from: 62.0, through: 400, by: 2) {
            monitor.handle(state(limited: true, platform: .slack, at: start.addingTimeInterval(second)), now: start.addingTimeInterval(second))
            monitor.tick(now: start.addingTimeInterval(second))
        }
        XCTAssertEqual(notifier.titles.filter { $0 == SpeakerNamesWatch.title }.count, 1, "one notification per call")
    }

    func testALimitedViewThatClearsStartsItsMinuteAgain() throws {
        let (notifier, start) = try startCall()
        monitor.handle(state(limited: true, at: start), now: start)
        monitor.handle(state(limited: false, at: start.addingTimeInterval(50)), now: start.addingTimeInterval(50))
        monitor.handle(state(limited: true, at: start.addingTimeInterval(55)), now: start.addingTimeInterval(55))
        monitor.tick(now: start.addingTimeInterval(100))
        XCTAssertFalse(notifier.titles.contains(SpeakerNamesWatch.title), "45 s of the second stretch")
        monitor.tick(now: start.addingTimeInterval(115))
        XCTAssertEqual(notifier.posted.last?.body, "Keep the call's tab open and visible to get names again. The recording continues.")
    }

    func testSilenceAfterSpeakersWereReportedNotifiesAfter90Seconds() throws {
        let (notifier, start) = try startCall(platform: .slack)
        monitor.handle(state(speakers: ["Ann"], platform: .slack, at: start.addingTimeInterval(96)), now: start.addingTimeInterval(96))
        monitor.tick(now: start.addingTimeInterval(96 + 88))
        XCTAssertFalse(notifier.titles.contains(SpeakerNamesWatch.title))
        monitor.tick(now: start.addingTimeInterval(96 + 90))
        monitor.tick(now: start.addingTimeInterval(96 + 300))
        XCTAssertEqual(notifier.titles.filter { $0 == SpeakerNamesWatch.title }.count, 1)
    }

    func testSilenceFromAPageThatNeverNamedASpeakerSaysNothing() throws {
        let (notifier, start) = try startCall()
        monitor.handle(state(at: start), now: start)
        monitor.tick(now: start.addingTimeInterval(600))
        XCTAssertFalse(notifier.titles.contains(SpeakerNamesWatch.title), "that case has its own warning (no speaker events)")
    }

    func testAnotherTabsStateDoesNotCountAndTheNextCallStartsAfresh() throws {
        let (notifier, start) = try startCall()
        monitor.handle(state(speakers: ["Ann"], at: start), now: start)
        // Another tab keeps reporting; the recorded call's page is silent.
        monitor.handle(ExtensionEvent(type: .meeting, platform: .meet, tabId: 9, inMeeting: true, activeSpeakers: ["Eve"]), now: start.addingTimeInterval(80))
        monitor.tick(now: start.addingTimeInterval(91))
        XCTAssertEqual(notifier.titles.filter { $0 == SpeakerNamesWatch.title }.count, 1)
        XCTAssertEqual(recorder.recording?.namesWatch.notified, true)
        XCTAssertEqual(ActiveRecording(meetingID: UUID(), recorder: recorder.recording!.recorder, candidateKey: nil, sourceKey: nil).namesWatch,
                       SpeakerNamesWatch(), "a new recording has a new watch")
    }

    /// After a reload, the tab has a new call ID, so its state and speakers are found only under the new key.
    func testSpeakersAndNamesFollowAHandOverAfterAReload() throws {
        let now = Date()
        let id = try XCTUnwrap(recorder.start(MeetingCandidate(key: key, platform: .meet, title: "Standup"), manual: false))
        monitor.handle(ExtensionEvent(type: .ended, platform: .meet, tabId: 3, ts: now.timeIntervalSince1970 * 1000), now: now)
        func reloaded(_ speaker: String, after seconds: TimeInterval) {
            let time = now.addingTimeInterval(seconds)
            monitor.handle(ExtensionEvent(type: .meeting, platform: .meet, tabId: 3, callId: 200, inMeeting: true, participants: ["Ann", "Bob"],
                                          activeSpeakers: [speaker], ts: time.timeIntervalSince1970 * 1000), now: time)
        }
        reloaded("Eve", after: 1)
        XCTAssertNil(monitor.tracker.state(forKey: key), "the old key finds nothing")
        monitor.handOver(to: try XCTUnwrap(monitor.candidates(now: now.addingTimeInterval(2)).first))
        let newKey = BrowserMeetingTracker.key(tabId: 3, callId: 200)
        XCTAssertEqual(recorder.recording?.sourceKey, newKey)
        XCTAssertNotNil(monitor.tracker.state(forKey: newKey))
        reloaded("Ann", after: 3)
        reloaded("Bob", after: 4)
        monitor.tick(now: now.addingTimeInterval(5))
        let meeting = try XCTUnwrap(library.meeting(id))
        XCTAssertEqual(meeting.speakerEvents.first?.names, ["Ann"])
        XCTAssertEqual(Set(meeting.attendees), ["Ann", "Bob"])
        XCTAssertEqual(meeting.title, "Standup", "still the same meeting")
        XCTAssertEqual(library.meetings.count, 1)
    }
}
