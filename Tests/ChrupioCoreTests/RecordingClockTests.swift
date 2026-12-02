import Foundation
@testable import ChrupioCore
import XCTest

final class RecordingClockTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testAwakeTimeCountsInFull() {
        var clock = RecordingClock(start: start, awake: 1_000)
        XCTAssertEqual(clock.offset(at: start + 60, awake: 1_060), 60, accuracy: 0.001)
        // A headset gone for half an hour while the Mac is awake: its track is padded so it stays in step.
        XCTAssertEqual(clock.offset(at: start + 1_860, awake: 2_860), 1_860, accuracy: 0.001)
        XCTAssertEqual(clock.skipped, 0)
    }

    /// The lid closed mid-call and the stop ran only after wake: the hours asleep are not written as silence.
    func testALongSleepIsLeftOut() {
        var clock = RecordingClock(start: start, awake: 1_000)
        _ = clock.offset(at: start + 600, awake: 1_600)
        let afterWake = clock.offset(at: start + 600 + 8 * 3_600 + 2, awake: 1_602)
        XCTAssertEqual(afterWake, 602, accuracy: 0.001)
        XCTAssertEqual(clock.skipped, 8 * 3_600, accuracy: 0.001)
        XCTAssertEqual(clock.offset(at: start + 600 + 8 * 3_600 + 12, awake: 1_612), 612, accuracy: 0.001, "left out for good")
    }

    func testAShortSleepIsPaddedLikeAnyGap() {
        var clock = RecordingClock(start: start, awake: 1_000)
        let short = RecordingClock.longestSleepKept - 1
        XCTAssertEqual(clock.offset(at: start + 10 + short, awake: 1_010), 10 + short, accuracy: 0.001)
        XCTAssertEqual(clock.skipped, 0)
    }

    /// The offset a stop is padded to is that of the request, so a stop that runs late adds no silence.
    func testOffsetOfAnEarlierMoment() {
        var clock = RecordingClock(start: start, awake: 1_000)
        _ = clock.offset(at: start + 900, awake: 1_900)
        XCTAssertEqual(clock.offset(of: start + 600), 600, accuracy: 0.001)
        // Asked for before a sleep that has since been left out: nothing past the audio already written.
        _ = clock.offset(at: start + 900 + 3_600, awake: 1_901)
        XCTAssertLessThanOrEqual(clock.offset(of: start + 600), 600)
        XCTAssertEqual(clock.offset(of: start - 5), 0)
    }

    /// The lid closed, the stop was asked for, and the last audio was drained only after the wake: the drain reads
    /// the clock first and leaves the sleep out, but the stop was asked for before it.
    func testASleepAfterTheMomentAskedAboutIsNotSubtracted() {
        var clock = RecordingClock(start: start, awake: 1_000)
        _ = clock.offset(at: start + 600, awake: 1_600)
        let requested = start + 601
        let afterWake = clock.offset(at: start + 601 + 8 * 3_600 + 2, awake: 1_603)
        XCTAssertEqual(clock.offset(of: requested), 601, accuracy: 0.001)
        XCTAssertEqual(min(clock.offset(of: requested), afterWake), 601, accuracy: 0.001, "what the stop pads to")
        // A second sleep: the first one came before a later moment and is left out of it, the second is not.
        _ = clock.offset(at: start + 601 + 8 * 3_600 + 60, awake: 1_661)
        let second = start + 601 + 8 * 3_600 + 61
        _ = clock.offset(at: second + 3_600, awake: 1_663)
        XCTAssertEqual(clock.offset(of: second), 662, accuracy: 0.001)
        XCTAssertEqual(clock.skipped, 8 * 3_600 + 3_599, accuracy: 0.001)
    }

    /// A wall clock set back and later forward again (a time-zone fix, a time server) passed no time asleep.
    func testAClockSetBackAndForwardAgainIsNotSleep() {
        var clock = RecordingClock(start: start, awake: 1_000)
        _ = clock.offset(at: start + 600, awake: 1_600)
        _ = clock.offset(at: start + 610 - 300, awake: 1_610)
        XCTAssertEqual(clock.offset(at: start + 620, awake: 1_620), 620, accuracy: 0.001)
        XCTAssertEqual(clock.skipped, 0)
        XCTAssertEqual(clock.offset(at: start + 680, awake: 1_680), 680, accuracy: 0.001, "the set-back is made up for only once")
    }

    /// Only the part of a forward jump beyond what the clock was set back by is sleep.
    func testASleepAfterAClockSetBackIsStillLeftOut() {
        var clock = RecordingClock(start: start, awake: 1_000)
        _ = clock.offset(at: start + 600 - 300, awake: 1_600)
        let afterWake = clock.offset(at: start + 602 - 300 + 3_600, awake: 1_602)
        XCTAssertEqual(clock.skipped, 3_300, accuracy: 0.001)
        XCTAssertEqual(afterWake, 602, accuracy: 0.001)
    }
}
