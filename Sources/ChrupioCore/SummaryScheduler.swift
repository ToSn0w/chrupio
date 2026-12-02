import Foundation
import Observation

/// Writes a meeting's summary; `ClaudeSummarizer` in the app, a fake in tests.
public protocol MeetingSummarizing: Sendable {
    func summarize(_ meeting: Meeting) async throws -> MeetingSummary
}

extension ClaudeSummarizer: MeetingSummarizing {}

/// What the summary scheduler asks the rest of the app.
@MainActor
public protocol SummarySchedulerEnvironment: AnyObject {
    /// A call is being recorded; summaries wait for it to end.
    var isRecording: Bool { get }
    /// "Write summaries with Claude" is on. Off: nothing is sent to Anthropic, not even a retry.
    var claudeEnabled: Bool { get }
    /// The meeting's transcript is still being written (recorded now, chunks queued, or finishing).
    func isTranscriptOpen(_ id: UUID) -> Bool
    /// Recording, transcribing, diarizing or summarizing.
    func isBusy(_ id: UUID) -> Bool
    /// The project roster's expected attendees for a meeting with this title.
    func expectedAttendees(for title: String) -> [String]?
    /// A summarizer set up for this meeting (project context, template, known people, timeout).
    func makeSummarizer(for meeting: Meeting) -> MeetingSummarizing
    /// Summaries started or ended: App Nap may need holding off or may be allowed again.
    func activityChanged()
}

/// Summarizes meetings once their transcript is final: fragments are flagged instead (unless forced), summaries
/// asked for during a call wait for it to end, a rewrite keeps ticked action items and adopts the suggested title
/// and attendees, a retryable failure is retried on a backoff (three failures at most, not counting those
/// `SummaryPending.countsTowardMaximum` leaves out; one meeting at a time), and
/// a summary asked for while one is running is redone when it lands.
@MainActor
@Observable
public final class SummaryScheduler {
    /// Summaries waiting for the current call to end.
    public private(set) var postCallHold = PostCallHold()

    @ObservationIgnored private let library: MeetingLibrary
    @ObservationIgnored public weak var environment: SummarySchedulerEnvironment?
    @ObservationIgnored public weak var notifier: MeetingNotifying?
    /// Last check for failed summaries whose retry is due; distantPast retries every pending one at launch.
    @ObservationIgnored private var lastRetryCheck = Date.distantPast
    /// Due retries still to run, in order; they run one at a time so a launch doesn't start every pending summary at once.
    @ObservationIgnored private var retryQueue: [UUID] = []
    /// The retry running now; the next one starts when it ends.
    @ObservationIgnored private var retrying: UUID?
    /// Held summaries, and failed ones waiting for a retry, that the user asked for: these may replace an edited summary.
    @ObservationIgnored private var requestedHeld: Set<UUID> = []
    @ObservationIgnored private var requestedRetries: Set<UUID> = []

    public init(library: MeetingLibrary) {
        self.library = library
    }

    public var summarizing: Set<UUID> { library.phases.summarizing }

    /// Writes the meeting's summary. Without `force` (every automatic path) a fragment is only flagged; the user's
    /// own "Summarize" and "Retry now" pass `force`, which also starts the count of failed attempts afresh.
    public func summarize(_ meetingID: UUID, force: Bool = false) {
        start(meetingID, force: force, requested: force)
    }

    /// `summarize`; false when nothing was started (summaries off, a transcript still open, a fragment, a held call).
    @discardableResult
    private func start(_ meetingID: UUID, force: Bool = false, requested: Bool = false) -> Bool {
        guard let environment, environment.claudeEnabled else { return false }
        let phase = library.phases[meetingID]
        // Never summarize a transcript that is still being written.
        guard phase?.isSummarizing != true, phase != .diarizing, !environment.isTranscriptOpen(meetingID),
              var meeting = library.meeting(meetingID) else { return false }
        if !requested, meeting.summary?.isEdited == true {
            CoreLog.coordinator.info("\(meetingID, privacy: .public) keeps its edited summary")
            // Its retry would be refused every time; one the user asked for still runs.
            if meeting.summaryPending != nil, !requestedRetries.contains(meetingID) { library.update(meetingID) { $0.summaryPending = nil } }
            return false
        }
        if !requested, MeetingFragment.isFragment(meeting) {
            CoreLog.coordinator.info("\(meetingID, privacy: .public) is a fragment; no summary")
            if meeting.fragment != true { library.update(meetingID) { $0.fragment = true; $0.summaryPending = nil } }
            return false
        }
        if postCallHold.holdSummary(meetingID, recording: environment.isRecording) {
            if requested { requestedHeld.insert(meetingID) }
            CoreLog.coordinator.info("summary of \(meetingID, privacy: .public) waits for the call to end")
            return false
        }
        // Meetings recorded before expected attendees existed get them now, for owner checks and the prompt.
        if meeting.expectedAttendees == nil, let expected = environment.expectedAttendees(for: meeting.title), !expected.isEmpty {
            meeting.expectedAttendees = expected
            library.update(meetingID) { $0.expectedAttendees = expected }
        }
        library.phases.send(.summaryStarted, to: meetingID)
        let previousError: String? = if case .summarizing(_, let error) = library.phases[meetingID] { error } else { nil }
        environment.activityChanged()
        library.update(meetingID) { $0.status = .summarizing }
        let summarizer = environment.makeSummarizer(for: meeting)
        Task {
            let outcome: MeetingPhase.Event
            // The rest of a batch of retries waits when this failure would repeat for every meeting.
            var stopsBatch = false
            do {
                var summary = try await summarizer.summarize(meeting)
                // Heard-only people live on the meeting, so they outlast a summary the user edits.
                let heard = summary.heardAttendees
                summary.heardAttendees = []
                var kept = false
                library.update(meetingID) {
                    // Edited while this was written: only a rewrite the user asked for replaces it, and keeps it as a note.
                    if let edited = $0.summary, edited.isEdited {
                        guard requested else {
                            kept = true
                            $0.status = .done
                            $0.summaryPending = nil
                            return
                        }
                        $0.notes = ($0.notes ?? []) + [MeetingNote(author: "Edited summary", text: edited.markdown)]
                    }
                    // A rewrite keeps the ticks the user already made.
                    if let old = $0.summary?.markdown { summary.markdown = ActionItem.carryingDone(from: old, into: summary.markdown) }
                    $0.summary = summary
                    $0.status = .done
                    // Only a title the app made up is replaced; attendees only when the call reported none.
                    $0.adoptSuggestedTitle(summary.suggestedTitle)
                    $0.fillAttendeesFromSpeakers()
                    $0.heardAttendees = heard.isEmpty ? nil : heard
                    // Transcription and audio warnings stay; only the earlier summary failure is resolved, including one
                    // saved before summaryError existed.
                    if $0.error == previousError || $0.error == $0.summaryPending?.reason || $0.error == $0.summaryError
                        || ($0.summaryError == nil && ClaudeSummarizerError.isSummaryFailure($0.error)) { $0.error = nil }
                    $0.summaryPending = nil
                    $0.summaryError = nil
                }
                requestedRetries.remove(meetingID)
                if kept {
                    notifier?.post(title: meeting.title, body: MeetingSummary.editKeptMessage, meetingID: meeting.id)
                } else {
                    notifier?.post(title: "Meeting notes ready", body: meeting.title, meetingID: meeting.id)
                }
                outcome = .summarySucceeded
            } catch is ClaudeSummariesOff {
                // Turned off mid-summary: the partial result is dropped, and the meeting keeps the summary, error and
                // retry it had before. Not a failure, so nothing is notified or retried.
                CoreLog.coordinator.info("summary of \(meetingID, privacy: .public) stopped: Claude summaries are off")
                library.update(meetingID) { $0.status = .done }
                outcome = .summaryStopped
            } catch {
                let message = error.localizedDescription
                let retry = SummaryPending.isRetryable(error)
                stopsBatch = SummaryPending.stopsBatch(error)
                // A summary the user asked for starts the count afresh, so "Retry now" gets its own automatic retries.
                // Not every failure counts toward the three attempts (`countsTowardMaximum`).
                let pending = SummaryPending.failed(force ? nil : meeting.summaryPending, reason: message,
                                                    counts: SummaryPending.countsTowardMaximum(error))
                if requested, retry, !pending.isExhausted { requestedRetries.insert(meetingID) } else { requestedRetries.remove(meetingID) }
                outcome = .summaryFailed(reason: message)
                library.update(meetingID) {
                    $0.status = .done
                    // A transcription or audio warning stays; the failure is shown next to it.
                    if $0.error == nil || $0.error == previousError || $0.error == $0.summaryError
                        || $0.error == $0.summaryPending?.reason || ClaudeSummarizerError.isSummaryFailure($0.error) { $0.error = message }
                    $0.summaryError = message
                    // A final failure also ends any retry left from an earlier one.
                    $0.summaryPending = retry ? pending : nil
                }
                // The first failure and the one that ends the retries notify; the retries between are shown on the meeting.
                if meeting.summaryPending == nil || force || !retry || pending.isExhausted {
                    let body = !retry ? message
                        : pending.isExhausted ? message + " Chrupio stopped retrying; use Retry now on the meeting."
                        : message + " Retrying at \(pending.nextAttempt.formatted(date: .omitted, time: .shortened))."
                    notifier?.post(title: "Couldn't write the summary", body: body, meetingID: meeting.id)
                }
            }
            let rerun = if case .summarizing(true, _) = library.phases[meetingID] { true } else { false }
            library.phases.send(outcome, to: meetingID)
            // A rerun that starts keeps the batch waiting for it.
            if rerun, start(meetingID, requested: requested) { return }
            if retrying == meetingID { retryEnded(stopsBatch: stopsBatch) }
        }
        return true
    }

    /// The speaker names changed: a running summary read the old labels and is redone when it lands; otherwise
    /// the summary is written again now, unless the user edited it (the edit already swapped the label in its text,
    /// and a rewrite would discard their wording). Returns whether the summary is being rewritten.
    @discardableResult
    public func namesChanged(_ meetingID: UUID) -> Bool {
        if library.phases[meetingID]?.isSummarizing == true {
            library.phases.send(.rerunRequested, to: meetingID)
            return true
        }
        if library.meeting(meetingID)?.summary?.isEdited == true {
            CoreLog.coordinator.info("\(meetingID, privacy: .public) keeps its edited summary after a speaker was named")
            return false
        }
        return start(meetingID)
    }

    /// Picks the summary template by hand and writes the summary with it.
    public func setTemplate(_ meetingID: UUID, _ template: SummaryTemplate) {
        library.update(meetingID) { $0.summaryTemplate = template.rawValue }
        summarize(meetingID, force: true)
    }

    /// Summarizes again, every 30 s, the meetings whose failed summary is due for a retry; at launch, all of them.
    /// They run one at a time, and the batch stops at the first failure every meeting would share (`stopsBatch`).
    public func retryPendingIfDue(now: Date) {
        // Off doesn't move lastRetryCheck. Turned back on, only the retries already due run; if summaries were off
        // since launch, the launch check is still unused, so every pending one runs.
        guard now.timeIntervalSince(lastRetryCheck) >= 30, let environment, environment.claudeEnabled else { return }
        // A batch still running is not joined by a second one; what became due meanwhile is found by the next check.
        guard retrying == nil else { return }
        let launch = lastRetryCheck == .distantPast
        lastRetryCheck = now
        retryQueue = SummaryPending.due(library.meetings, now: now, launch: launch)
        startNextRetry()
    }

    /// Starts the first queued retry that can run now; ones that are busy or no longer pending are passed over.
    private func startNextRetry() {
        while !retryQueue.isEmpty {
            let id = retryQueue.removeFirst()
            guard let environment, !environment.isBusy(id), library.meeting(id)?.summaryPending?.isExhausted == false else { continue }
            CoreLog.coordinator.info("retrying the summary of \(id, privacy: .public)")
            retrying = id
            if start(id, requested: requestedRetries.contains(id)) { return }
            retrying = nil
        }
    }

    /// The running retry ended. After a failure the other meetings would hit too, the rest of the batch is not
    /// tried: no attempt is counted for them, and the ones already due wait as long as after a first failure.
    private func retryEnded(stopsBatch: Bool) {
        retrying = nil
        guard stopsBatch else { return startNextRetry() }
        let earliest = Date().addingTimeInterval(SummaryPending.backoff[0])
        for id in retryQueue {
            library.update(id) { $0.summaryPending = $0.summaryPending?.postponed(until: earliest) }
        }
        retryQueue = []
    }

    /// The call ended: the summaries held during it start, in the order asked.
    public func releaseHeld() {
        let requested = requestedHeld
        requestedHeld = []
        for id in postCallHold.release() { start(id, requested: requested.contains(id)) }
    }

    /// A deleted meeting is never summarized.
    public func forget(_ meetingID: UUID) {
        postCallHold.forget(meetingID)
        requestedHeld.remove(meetingID)
        requestedRetries.remove(meetingID)
    }
}
