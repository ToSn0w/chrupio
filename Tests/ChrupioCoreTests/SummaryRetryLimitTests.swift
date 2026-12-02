import Foundation
@testable import ChrupioCore
import XCTest

/// The cap on automatic summary retries, retries one at a time, and a user-edited summary surviving a speaker name.
@MainActor
final class SummaryRetryLimitTests: XCTestCase {
    private var library: MeetingLibrary!
    private var environment: FakeSummaryEnvironment!
    private var notifier: FakeNotifier!
    private var scheduler: SummaryScheduler!

    override func setUp() async throws {
        library = MeetingLibrary(saver: FakeSaver())
        environment = FakeSummaryEnvironment()
        notifier = FakeNotifier()
        scheduler = SummaryScheduler(library: library)
        scheduler.environment = environment
        scheduler.notifier = notifier
    }

    private func meeting(pending: SummaryPending? = nil) -> Meeting {
        let start = Date().addingTimeInterval(-3_600)
        let segments = (0..<5).map { TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 5, speaker: .remote("Speaker 1"), text: "Line \($0)") }
        var meeting = Meeting(title: "Browser call", platform: .meet, startedAt: start, endedAt: start.addingTimeInterval(600),
                              segments: segments, status: .done)
        meeting.summaryPending = pending
        library.add([meeting])
        return meeting
    }

    private func attempts(_ id: UUID) -> Int? { library.meeting(id)?.summaryPending?.attempts }

    func testTheThirdFailureEndsTheAutomaticRetriesAndRetryNowStartsAfresh() async {
        let call = meeting()
        (1...4).forEach { _ in environment.summarizer.script(.failure(FakeSummaryError())) }
        scheduler.summarize(call.id)
        var reached = await until { self.attempts(call.id) == 1 && self.library.phases[call.id]?.isSummarizing != true }
        XCTAssertTrue(reached)
        // Launch retries it; then each retry as it falls due.
        scheduler.retryPendingIfDue(now: Date())
        reached = await until { self.attempts(call.id) == 2 && self.library.phases[call.id]?.isSummarizing != true }
        XCTAssertTrue(reached)
        scheduler.retryPendingIfDue(now: Date().addingTimeInterval(3_600))
        reached = await until { self.attempts(call.id) == 3 && self.library.phases[call.id]?.isSummarizing != true }
        XCTAssertTrue(reached)

        // Three failures: the error stays, nothing more is scheduled, and the user is told once more.
        XCTAssertEqual(library.meeting(call.id)?.summaryPending?.isExhausted, true)
        XCTAssertEqual(library.meeting(call.id)?.summaryError, "Claude: session limit")
        XCTAssertEqual(notifier.posted.count, 2, "the first failure and the last one")
        XCTAssertTrue(notifier.posted.last?.body.contains("stopped retrying") == true)
        scheduler.retryPendingIfDue(now: Date().addingTimeInterval(30 * 86_400))
        await settle()
        XCTAssertEqual(environment.summarizer.callCount, 3)

        // "Retry now" still works and counts from one again.
        scheduler.summarize(call.id, force: true)
        reached = await until { self.environment.summarizer.callCount == 4 && self.attempts(call.id) == 1 }
        XCTAssertTrue(reached)
        XCTAssertEqual(library.meeting(call.id)?.summaryPending?.isExhausted, false)
    }

    func testPendingSummariesAreRetriedOneAtATime() async {
        let pending = SummaryPending(reason: "x", attempts: 1, nextAttempt: .distantPast)
        let calls = [meeting(pending: pending), meeting(pending: pending), meeting(pending: pending)]
        environment.summarizer.holds = true
        scheduler.retryPendingIfDue(now: Date())
        let started = await until { self.environment.summarizer.isWaiting }
        XCTAssertTrue(started)
        await settle()
        XCTAssertEqual(environment.summarizer.callCount, 1, "the launch starts one summary, not every pending one")
        XCTAssertEqual(scheduler.summarizing.count, 1)
        // A check during the batch starts nothing beside it.
        scheduler.retryPendingIfDue(now: Date().addingTimeInterval(60))
        await settle()
        XCTAssertEqual(environment.summarizer.callCount, 1)

        environment.summarizer.open()
        let done = await until { calls.allSatisfy { self.library.meeting($0.id)?.summary != nil } }
        XCTAssertTrue(done, "the rest follow, each after the one before")
        XCTAssertEqual(environment.summarizer.callCount, 3)
    }

    func testAUsageLimitStopsTheBatchWithoutCountingTheOthers() async {
        let soon = Date().addingTimeInterval(-60)
        let first = meeting(pending: SummaryPending(reason: "x", attempts: 1, nextAttempt: soon.addingTimeInterval(-600)))
        let second = meeting(pending: SummaryPending(reason: "x", attempts: 1, nextAttempt: soon))
        let later = Date().addingTimeInterval(7_200)
        let third = meeting(pending: SummaryPending(reason: "x", attempts: 2, nextAttempt: later))
        environment.summarizer.script(.failure(ClaudeSummarizerError.usageLimit("resets at 3pm")))
        scheduler.retryPendingIfDue(now: Date())
        let failed = await until { self.library.meeting(first.id)?.summaryPending?.waits == 1 }
        XCTAssertTrue(failed)
        await settle()
        XCTAssertEqual(attempts(first.id), 1, "a usage limit is waited out, not counted as an attempt")
        XCTAssertEqual(environment.summarizer.callCount, 1, "the others would hit the same limit")
        XCTAssertEqual(attempts(second.id), 1, "no attempt is counted for a meeting that wasn't tried")
        XCTAssertEqual(attempts(third.id), 2)
        let wait = library.meeting(second.id)?.summaryPending?.nextAttempt.timeIntervalSinceNow ?? 0
        XCTAssertTrue((280...300).contains(wait), "an overdue one waits as after a first failure, not 30 s")
        XCTAssertEqual(library.meeting(third.id)?.summaryPending?.nextAttempt, later, "one due later keeps its time")
        XCTAssertNil(library.meeting(second.id)?.summary)

        // Any other failure lets the batch go on.
        for error in [ClaudeSummarizerError.notLoggedIn, .notInstalled] { XCTAssertTrue(SummaryPending.stopsBatch(error)) }
        environment.summarizer.script(.failure(ClaudeSummarizerError.timedOut))
        scheduler.retryPendingIfDue(now: Date().addingTimeInterval(8_000))
        let rest = await until { self.library.meeting(second.id)?.summary != nil && self.library.meeting(third.id)?.summary != nil }
        XCTAssertTrue(rest, "after a timeout the next meetings are still tried")
        XCTAssertEqual(attempts(first.id), 2, "the earliest due one ran first and timed out")
        XCTAssertEqual(environment.summarizer.callCount, 4)
    }

    func testNamesChangedLeavesAnEditedSummaryAlone() async {
        let edited = meeting()
        library.update(edited.id) { $0.summary = MeetingSummary(markdown: "## Summary\nMine.", model: "haiku, edited") }
        XCTAssertFalse(scheduler.namesChanged(edited.id))
        await settle()
        XCTAssertEqual(environment.summarizer.callCount, 0)
        XCTAssertEqual(library.meeting(edited.id)?.summary?.markdown, "## Summary\nMine.")

        let generated = meeting()
        library.update(generated.id) { $0.summary = MeetingSummary(markdown: "## Summary\nClaude's.", model: "haiku") }
        XCTAssertTrue(scheduler.namesChanged(generated.id))
        let rewritten = await until { self.library.meeting(generated.id)?.summary?.markdown == "Notes" }
        XCTAssertTrue(rewritten)
        XCTAssertFalse(MeetingSummary(markdown: "x", model: "haiku").isEdited)
        XCTAssertTrue(MeetingSummary(markdown: "x", model: "Claude Code, edited").isEdited)
    }

    func testUsageLimitNoLoginAndNoClaudeCodeDoNotCountAsAttempts() async {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var pending: SummaryPending?
        // A usage limit that lasts all day: the meeting is still waiting, never given up on.
        for round in 1...40 {
            pending = SummaryPending.failed(pending, reason: "limit", counts: false, now: start)
            XCTAssertEqual(pending?.attempts, 0)
            XCTAssertEqual(pending?.isExhausted, false)
            XCTAssertEqual(pending?.nextAttempt, start.addingTimeInterval(round == 1 ? 300 : round == 2 ? 900 : 1_800), "5 minutes, 15, then every 30")
        }
        // A failure that counts starts the ordinary backoff; the waits before it are forgotten.
        pending = SummaryPending.failed(pending, reason: "timed out", now: start)
        XCTAssertEqual(pending?.attempts, 1)
        XCTAssertNil(pending?.waits)
        pending = SummaryPending.failed(pending, reason: "limit", counts: false, now: start)
        XCTAssertEqual(pending?.attempts, 1, "a wait keeps the count")
        for error in [ClaudeSummarizerError.usageLimit("x"), .notLoggedIn, .notInstalled, .launchFailed("x")] { XCTAssertFalse(SummaryPending.countsTowardMaximum(error)) }
        for error in [ClaudeSummarizerError.timedOut, .failed("x"), .afterSending(.launchFailed("x"))] { XCTAssertTrue(SummaryPending.countsTowardMaximum(error)) }
        XCTAssertTrue(SummaryPending.countsTowardMaximum(FakeSummaryError()))

        // Through the scheduler: four usage limits in a row leave the meeting pending, then the summary lands.
        let call = meeting()
        (1...4).forEach { _ in environment.summarizer.script(.failure(ClaudeSummarizerError.usageLimit("resets at 3pm"))) }
        scheduler.summarize(call.id)
        var reached = await until { self.library.meeting(call.id)?.summaryPending?.waits == 1 && self.library.phases[call.id]?.isSummarizing != true }
        XCTAssertTrue(reached)
        for round in 2...4 {
            scheduler.retryPendingIfDue(now: Date().addingTimeInterval(Double(round) * 7_200))
            reached = await until { self.library.meeting(call.id)?.summaryPending?.waits == round && self.library.phases[call.id]?.isSummarizing != true }
            XCTAssertTrue(reached, "round \(round)")
        }
        XCTAssertEqual(attempts(call.id), 0)
        XCTAssertEqual(library.meeting(call.id)?.summaryPending?.isExhausted, false)
        XCTAssertEqual(notifier.posted.count, 1, "told once, not at every wait")
        XCTAssertTrue(notifier.posted.first?.body.contains("Retrying at") == true)
        scheduler.retryPendingIfDue(now: Date().addingTimeInterval(86_400))
        reached = await until { self.library.meeting(call.id)?.summary != nil }
        XCTAssertTrue(reached, "the limit reset: the summary is written without anyone pressing Retry now")
    }

    func testAttemptsSavedBeforeTheLimitExistedStartAfreshOnce() throws {
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        // The version before stopped at nothing: 3 or 7 attempts there never meant "given up".
        for attempts in [3, 7] {
            let old = try decoder.decode(SummaryPending.self, from: Data(#"{"reason":"Claude Code hit its usage limit: x","attempts":\#(attempts),"nextAttempt":0}"#.utf8))
            XCTAssertEqual(old.attempts, 0)
            XCTAssertFalse(old.isExhausted)
            XCTAssertEqual(old.reason, "Claude Code hit its usage limit: x")
        }
        let young = try decoder.decode(SummaryPending.self, from: Data(#"{"reason":"x","attempts":2,"nextAttempt":0}"#.utf8))
        XCTAssertEqual(young.attempts, 2, "below the limit the count is kept")

        // Exhausted by this version: saved with the limit, so it stays exhausted.
        var pending: SummaryPending?
        (1...3).forEach { _ in pending = SummaryPending.failed(pending, reason: "timed out") }
        let data = try encoder.encode(pending)
        XCTAssertNotNil(try (JSONSerialization.jsonObject(with: data) as? [String: Any])?["retryLimit"])
        let round = try decoder.decode(SummaryPending.self, from: data)
        XCTAssertEqual(round, pending)
        XCTAssertTrue(round.isExhausted)

        // Old data is given its fresh count once: saved again and then exhausted, it is not reset a second time.
        var old = try decoder.decode(SummaryPending.self, from: Data(#"{"reason":"x","attempts":5,"nextAttempt":0}"#.utf8))
        (1...3).forEach { _ in old = SummaryPending.failed(old, reason: "timed out") }
        XCTAssertTrue(try decoder.decode(SummaryPending.self, from: encoder.encode(old)).isExhausted)

        // In a whole meeting file, as the app reads it.
        var meeting = Meeting(title: "Call", platform: .meet)
        meeting.summaryPending = SummaryPending(reason: "x", attempts: 1, nextAttempt: Date(timeIntervalSince1970: 0))
        let json = try XCTUnwrap(String(data: encoder.encode(meeting), encoding: .utf8))
        let aged = json.replacingOccurrences(of: #""retryLimit":3"#, with: #""legacy":0"#).replacingOccurrences(of: #""attempts":1"#, with: #""attempts":4"#)
        XCTAssertNotEqual(aged, json)
        let loaded = try decoder.decode(Meeting.self, from: Data(aged.utf8))
        XCTAssertEqual(loaded.summaryPending?.attempts, 0)
        XCTAssertEqual(SummaryPending.due([loaded], now: Date()), [loaded.id], "it is retried again")
    }
}
