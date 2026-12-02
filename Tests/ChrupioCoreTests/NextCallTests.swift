import Foundation
@testable import ChrupioCore
import XCTest

/// Calls that come one after another while a recording runs.
final class NextCallTests: XCTestCase {
    private struct Event: Equatable {
        var time: TimeInterval
        var action: MeetingDetector.Action
    }

    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private var detector = MeetingDetector()
    private var blocks = StopBlocks()

    override func setUp() {
        detector = MeetingDetector()
        blocks = StopBlocks()
    }

    private func meet(_ callId: Int, tab: Int = 7, code: String? = "abc-defg-hij") -> MeetingCandidate {
        MeetingCandidate(key: "chrome-tab:\(tab)#\(callId)", platform: .meet,
                         url: code.map { "https://meet.google.com/\($0)" }, replaces: "app:chrome")
    }

    private func checks(_ calls: [MeetingCandidate], from: TimeInterval, through: TimeInterval,
                        recording: RecordingKind = .automatic, autoRecord: Bool = true) -> [Event] {
        var events: [Event] = []
        let blocks = blocks
        for time in stride(from: from, through: through, by: 2) {
            if let action = detector.check(candidates: calls, now: t0 + time, autoRecord: autoRecord, recording: recording,
                                           mayStart: { blocks.match($0) == nil }) {
                events.append(Event(time: time, action: action))
            }
        }
        return events
    }

    /// Records the first call. It starts at 4 s, and these calls are reported until 18 s.
    private func record(_ calls: MeetingCandidate..., file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(checks(calls, from: 0, through: 4, recording: .idle), [Event(time: 4, action: .start(calls[0]))],
                       file: file, line: line)
        XCTAssertEqual(checks(calls, from: 6, through: 18), [], file: file, line: line)
    }

    // MARK: The same Meet code

    func testAReloadWithTheSameCodeContinuesTheMeeting() {
        record(meet(100))
        XCTAssertEqual(checks([], from: 20, through: 24), [])
        XCTAssertEqual(checks([meet(200)], from: 26, through: 60), [Event(time: 26, action: .handOver(meet(200)))])
    }

    func testTheSameCodeInAnotherTabContinuesWithoutFlippingBack() {
        record(meet(100), meet(100, tab: 8))
        XCTAssertEqual(checks([meet(100, tab: 8)], from: 20, through: 24),
                       [Event(time: 20, action: .handOver(meet(100, tab: 8)))])
        XCTAssertEqual(checks([meet(300), meet(100, tab: 8)], from: 26, through: 60), [], "the first tab is back")
    }

    func testTheSameCodeCountsForFifteenSeconds() {
        record(meet(100))
        XCTAssertEqual(checks([meet(200)], from: 33, through: 33), [Event(time: 33, action: .handOver(meet(200)))])

        setUp()
        record(meet(100))
        XCTAssertEqual(checks([meet(200)], from: 34, through: 34), [Event(time: 34, action: .stop)])
    }

    /// Guard: these behave as they do today.
    func testManualRecordingsAndFailedStartsDoNotMoveToANewKey() {
        for recording in [RecordingKind.manual, .idle] {
            setUp()
            detector.adopt(meet(100), now: t0)
            XCTAssertEqual(checks([meet(200)], from: 2, through: 20, recording: recording),
                           [Event(time: 16, action: .stop)], "\(recording)")
        }
    }

    // MARK: The next call

    private func tab(_ platform: Platform, _ callId: Int, tab: Int = 7) -> MeetingCandidate {
        MeetingCandidate(key: "chrome-tab:\(tab)#\(callId)", platform: platform, replaces: "app:chrome")
    }

    /// RG: call 1 ended at 20 s and call 2 appeared at 24 s, but call 1 was recorded until 34 s and call 2 from 40 s.
    func testAnotherMeetCodeIsRecordedWithoutWaitingOutTheGrace() {
        let next = meet(200, code: "xyz-defg-hij")
        record(meet(100))
        XCTAssertEqual(checks([], from: 20, through: 22), [])
        XCTAssertEqual(checks([next], from: 24, through: 60), [Event(time: 28, action: .switchTo(next))])
    }

    func testOneMissedCheckDoesNotSwitchToACallThatWasAlreadyOpen() {
        let other = meet(100, tab: 8, code: "xyz-defg-hij")
        record(meet(100))
        XCTAssertEqual(checks([meet(100), other], from: 20, through: 22), [], "it joins after the recording started")
        for start in stride(from: 24.0, through: 44, by: 4) {
            XCTAssertEqual(checks([other], from: start, through: start), [])
            XCTAssertEqual(checks([meet(100), other], from: start + 2, through: start + 2), [])
        }
        XCTAssertEqual(checks([other], from: 48, through: 60), [Event(time: 52, action: .switchTo(other))])
        XCTAssertEqual(checks([meet(300), other], from: 62, through: 100), [], "it doesn't switch back")
    }

    /// Whether this is a reload or another call is unclear, so it's a new meeting, as it already is after the grace.
    func testANewTeamsSlackOrUnclearCallIsANewMeeting() {
        for (call, next) in [(tab(.teams, 100), tab(.teams, 200)), (tab(.slack, 100), tab(.slack, 200)),
                             (tab(.teams, 100), MeetingCandidate(key: "zoom", platform: .zoom)),
                             (meet(100), meet(200, code: nil))] {
            setUp()
            record(call)
            XCTAssertEqual(checks([next], from: 20, through: 40), [Event(time: 24, action: .switchTo(next))], next.key)
        }
    }

    /// Guard: an open call that isn't known to be different, a mic-only call and a blocked call don't end the grace early.
    func testOtherCallsWaitOutTheGrace() {
        let chromeMic = MeetingCandidate(key: "app:chrome", platform: .other, endGrace: 5)
        let openTeams = tab(.teams, 100, tab: 8)
        record(tab(.teams, 100), openTeams)
        XCTAssertEqual(checks([openTeams], from: 20, through: 34), [Event(time: 34, action: .stop)])

        setUp()
        record(meet(100))
        XCTAssertEqual(checks([chromeMic], from: 20, through: 34), [Event(time: 34, action: .stop)])

        setUp()
        let stopped = meet(200, code: "xyz-defg-hij")
        blocks.stop([stopped], now: t0)
        record(meet(100))
        XCTAssertEqual(checks([stopped], from: 20, through: 60), [Event(time: 34, action: .stop)])
    }

    /// Guard: with nothing or a manual recording running, the detector works as it does today.
    func testOnlyAutomaticRecordingsSwitch() {
        for recording in [RecordingKind.manual, .idle] {
            setUp()
            detector.adopt(meet(100), now: t0)
            XCTAssertEqual(checks([meet(200, code: "xyz-defg-hij")], from: 2, through: 20, recording: recording),
                           [Event(time: 16, action: .stop)], "\(recording)")
        }
    }

    // MARK: A Meet call that was open when the recording started

    /// The other call was open first, so it doesn't end this one early, even if the other call reloads meanwhile.
    func testACallOpenFromTheStartLetsTheSameKeyReturn() {
        let other = meet(100, tab: 8, code: "xyz-defg-hij")
        for open in [other, meet(200, tab: 8, code: "xyz-defg-hij")] {
            setUp()
            record(meet(100), other)
            XCTAssertEqual(checks([open], from: 20, through: 26), [], open.key)
            XCTAssertEqual(checks([meet(100), open], from: 28, through: 60), [], open.key)
        }
    }

    func testACallOpenFromTheStartLetsAReloadReturn() {
        let other = meet(100, tab: 8, code: "xyz-defg-hij")
        record(meet(100), other)
        XCTAssertEqual(checks([other], from: 20, through: 26), [])
        XCTAssertEqual(checks([meet(300), other], from: 28, through: 60), [Event(time: 28, action: .handOver(meet(300)))])

        setUp()
        record(meet(100), other)
        XCTAssertEqual(checks([other], from: 20, through: 34), [Event(time: 34, action: .stop)], "it never returns")
    }

    // MARK: Auto off during a recording

    func testAutoOffKeepsTheNormalGrace() {
        for (call, next) in [(meet(100), meet(200, code: "xyz-defg-hij")), (tab(.teams, 100), tab(.teams, 200))] {
            setUp()
            record(call)
            XCTAssertEqual(checks([next], from: 20, through: 34, autoRecord: false), [Event(time: 34, action: .stop)], next.key)
        }
    }

    func testAutoOffStillContinuesTheSameCode() {
        let other = meet(100, tab: 8, code: "xyz-defg-hij")
        record(meet(100))
        XCTAssertEqual(checks([other], from: 20, through: 26, autoRecord: false), [])
        XCTAssertEqual(checks([meet(300), other], from: 28, through: 60, autoRecord: false),
                       [Event(time: 28, action: .handOver(meet(300)))])
    }
}
