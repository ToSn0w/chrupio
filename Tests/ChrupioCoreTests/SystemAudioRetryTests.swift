import Foundation
@testable import ChrupioCore
import XCTest

final class SystemAudioRetryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let deviceError = AudioRecorderError.coreAudio("AudioDeviceStart", -1)

    func testQuickFailuresAreTriedThreeTimesWithGrowingWaits() {
        var retry = SystemAudioRetry()
        var now = start
        for delay in [4.0, 10, 30] {
            retry.failed(deviceError, took: 0.1, at: now)
            XCTAssertFalse(retry.takeIfDue(now: now.addingTimeInterval(delay - 1)), "before \(delay) s")
            now = now.addingTimeInterval(delay)
            XCTAssertTrue(retry.takeIfDue(now: now), "after \(delay) s")
            XCTAssertFalse(retry.takeIfDue(now: now.addingTimeInterval(1_000)), "one start at a time")
        }
        retry.failed(deviceError, took: 0.1, at: now)
        XCTAssertFalse(retry.takeIfDue(now: now.addingTimeInterval(10_000)), "no more than three")
        XCTAssertNotNil(retry.error)
    }

    /// Guard: passes before the fix. Both failures may have shown macOS's prompt.
    func testAFailureThatMayHaveShownThePromptIsNotTriedAgain() {
        var creating = SystemAudioRetry()
        creating.failed(AudioRecorderError.coreAudio("AudioHardwareCreateProcessTap", -1), took: 0.1, at: start)
        XCTAssertFalse(creating.takeIfDue(now: start.addingTimeInterval(1_000)))
        var slow = SystemAudioRetry()
        slow.failed(deviceError, took: 2, at: start)
        XCTAssertFalse(slow.takeIfDue(now: start.addingTimeInterval(1_000)))
    }

    func testSuccessClearsTheErrorAndEndsTheRetries() {
        var retry = SystemAudioRetry()
        retry.failed(deviceError, took: 0.1, at: start)
        XCTAssertNotNil(retry.error)
        XCTAssertTrue(retry.takeIfDue(now: start.addingTimeInterval(4)))
        retry.succeeded()
        XCTAssertNil(retry.error)
        XCTAssertFalse(retry.takeIfDue(now: start.addingTimeInterval(1_000)))
    }
}
