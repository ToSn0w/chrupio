import Foundation
@testable import ChrupioCore
import XCTest

/// The detector with Stop's blocks, checked every 2 s as in the app.
final class StopDetectionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private var detector = MeetingDetector()
    private var blocks = StopBlocks()

    override func setUp() {
        detector = MeetingDetector()
        blocks = StopBlocks()
    }

    private func meet(_ callId: Int, tab: Int = 7, code: String = "abc-defg-hij") -> MeetingCandidate {
        MeetingCandidate(key: "chrome-tab:\(tab)#\(callId)", platform: .meet,
                         url: "https://meet.google.com/\(code)", replaces: "app:chrome")
    }
    private let chromeMic = MeetingCandidate(key: "app:chrome", platform: .other, endGrace: 5)

    private func checks(_ calls: [MeetingCandidate], from: TimeInterval, through: TimeInterval,
                     recording: RecordingKind = .idle, auto: Bool = true) -> [MeetingDetector.Action] {
        var actions: [MeetingDetector.Action] = []
        let blocks = blocks
        for time in stride(from: from, through: through, by: 2) {
            if let action = detector.check(candidates: calls, now: t0 + time, autoRecord: auto, recording: recording,
                                           mayStart: { blocks.match($0) == nil }) { actions.append(action) }
        }
        return actions
    }

    /// Records `call` from 0 s, then the user presses Stop at 30 s.
    private func recordThenStop(_ call: MeetingCandidate, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(checks([call], from: 0, through: 4), [.start(call)], file: file, line: line)
        XCTAssertEqual(checks([call], from: 6, through: 28, recording: .automatic), [], file: file, line: line)
        blocks.stop([call], now: t0 + 30)
    }

    // MARK: The original bugs

    /// E1: after a missed check, a reload or a rejoin, the tab reports a new call ID.
    func testStopLastsAfterAReloadOrRejoin() {
        recordThenStop(meet(100))
        XCTAssertEqual(checks([], from: 30, through: 38), [])
        XCTAssertEqual(checks([meet(200)], from: 40, through: 100), [])
    }

    /// N1: going to sleep resets the detector. The extension can also stop reporting for a while.
    func testStopLastsAfterSleepAndADropout() {
        recordThenStop(meet(100))
        detector.reset()
        XCTAssertEqual(checks([meet(100)], from: 3_600, through: 3_660), [])
        XCTAssertEqual(checks([], from: 3_662, through: 3_760), [])
        XCTAssertEqual(checks([meet(300)], from: 3_762, through: 3_820), [])
    }

    func testStopLastsAfterReopening() throws {
        recordThenStop(meet(100))
        let data = try JSONEncoder().encode(XCTUnwrap(blocks.saved))
        detector = MeetingDetector()
        blocks = StopBlocks(saved: try JSONDecoder().decode(StopBlocks.Saved.self, from: data))
        XCTAssertEqual(checks([meet(100)], from: 60, through: 120), [])
    }

    func testStopLastsAfterAutoIsTurnedOffAndOn() {
        recordThenStop(meet(100))
        XCTAssertEqual(checks([meet(100)], from: 30, through: 34, auto: false), [])
        XCTAssertEqual(checks([meet(100)], from: 36, through: 96), [])
    }

    func testStopLastsFromATabToChromeAndBack() {
        recordThenStop(meet(100))
        XCTAssertEqual(checks([chromeMic], from: 30, through: 90), [])
        XCTAssertEqual(checks([meet(200)], from: 92, through: 152), [])

        setUp()
        recordThenStop(chromeMic)
        XCTAssertEqual(checks([], from: 30, through: 40), [], "Chrome lets go of the mic for more than 5 s")
        XCTAssertEqual(checks([chromeMic], from: 42, through: 60), [])
        XCTAssertEqual(checks([meet(100)], from: 62, through: 120), [])
    }

    /// A stopped call left open must not keep another call from recording.
    func testAnotherMeetCodeRecordsWhileTheStoppedCallIsOpen() {
        recordThenStop(meet(100))
        let other = meet(100, tab: 8, code: "xyz-defg-hij")
        XCTAssertEqual(checks([meet(100), other], from: 30, through: 60), [.start(other)])
        // When that call ends, the recording can't move to the stopped one.
        XCTAssertEqual(checks([meet(100), other], from: 62, through: 70, recording: .automatic), [])
        XCTAssertEqual(checks([meet(100)], from: 72, through: 120, recording: .automatic), [.stop])
    }

    // MARK: Must keep working

    /// Guard: manual recordings use every call, unfiltered.
    func testABlockedManualCallIsFollowedAsToday() {
        blocks.stop([meet(100)], now: t0)
        detector.adopt(meet(100), now: t0) // What a manual start does.
        var renamed = meet(100)
        renamed.title = "Weekly sync"
        XCTAssertEqual(checks([renamed], from: 2, through: 30, recording: .manual), [])
        XCTAssertEqual(detector.active, renamed)

        setUp()
        blocks.stop([chromeMic], now: t0)
        detector.adopt(chromeMic, now: t0)
        XCTAssertEqual(checks([meet(100)], from: 2, through: 30, recording: .manual), [.handOver(meet(100))], "as today")
    }

    /// Guard: an automatic start that failed isn't repeated while the call stays open.
    func testAFailedStartIsNotRepeated() {
        XCTAssertEqual(checks([meet(100)], from: 0, through: 4), [.start(meet(100))])
        detector.adopt(meet(100), now: t0 + 5)
        XCTAssertEqual(checks([meet(100)], from: 6, through: 120), [])
    }

    /// Guard: a normal end adds no block, and the next call records.
    func testANormalEndBlocksNothing() {
        XCTAssertEqual(checks([meet(100)], from: 0, through: 4), [.start(meet(100))])
        XCTAssertEqual(checks([], from: 6, through: 20, recording: .automatic), [.stop])
        XCTAssertEqual(checks([meet(200)], from: 22, through: 30), [.start(meet(200))])
    }
}
