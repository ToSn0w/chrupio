import Foundation

/// What editing asks the rest of the app.
@MainActor
public protocol MeetingEditorEnvironment: AnyObject {
    /// Recording, transcribing, diarizing, summarizing or having its audio compressed.
    func isBusy(_ id: UUID) -> Bool
    /// A reported or typed name in the project roster's spelling.
    func canonicalName(_ name: String) -> String
    /// Learns the voice of a speaker the user named, off the main thread.
    func learnAssignment(_ edit: MeetingEdit, before: Meeting)
    func delete(_ meeting: Meeting)
}

/// Edits from the meeting window, the summary view and `chrupio-mcp`: each is applied to the meeting in memory and
/// saved at once, so a later save can't undo it. Naming a speaker waits for a running diarization and rewrites the
/// summary, unless the user edited it; merging folds a fragment into its neighbour.
@MainActor
public final class MeetingEditor {
    private let library: MeetingLibrary
    private let summaries: SummaryScheduler
    private let finisher: TranscriptFinisher
    public weak var environment: MeetingEditorEnvironment?

    public init(library: MeetingLibrary, summaries: SummaryScheduler, finisher: TranscriptFinisher) {
        self.library = library
        self.summaries = summaries
        self.finisher = finisher
    }

    public func rename(_ meetingID: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        library.update(meetingID) { $0.title = trimmed }
    }

    /// Also clears the summary failure when that is the error shown; one shown separately has its own dismissal.
    public func dismissError(_ meetingID: UUID) {
        library.update(meetingID) {
            if $0.separateSummaryError == nil { $0.summaryError = nil }
            $0.error = nil
        }
    }

    public func dismissSummaryError(_ meetingID: UUID) { library.update(meetingID) { $0.summaryError = nil } }

    /// Ticks or reopens an action item from the summary view.
    public func setActionItem(_ meetingID: UUID, number: Int, done: Bool) {
        _ = try? apply(.setActionItem(item: String(number), done: done), to: meetingID)
    }

    /// The notes the user types in the meeting window; empty text clears them.
    public func setTypedNotes(_ meetingID: UUID, _ text: String) {
        let notes = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard library.meeting(meetingID)?.typedNotes != notes else { return }
        library.update(meetingID) { $0.typedNotes = notes }
    }

    public func removeNote(_ meetingID: UUID, noteID: UUID) {
        library.update(meetingID) { meeting in
            meeting.notes?.removeAll { $0.id == noteID }
            if meeting.notes?.isEmpty == true { meeting.notes = nil }
        }
    }

    /// Applies an edit to the in-memory meeting and saves it, so a later save can't undo it.
    @discardableResult
    public func apply(_ edit: MeetingEdit, to meetingID: UUID) throws -> String {
        guard let index = library.index(of: meetingID) else {
            throw MeetingEdit.Failure.invalid("No meeting with id \(meetingID.uuidString).")
        }
        let title = library.meetings[index].title
        if case .setSummary = edit, library.phases[meetingID]?.isSummarizing == true {
            throw MeetingEdit.Failure.invalid("\"\(title)\" is being summarized right now; try again when it is done.")
        }
        var edit = edit
        if case .assignSpeaker(let speaker, let name) = edit {
            let canonical = environment?.canonicalName(name) ?? PersonName.stripMarkers(name)
            edit = .assignSpeaker(speaker: speaker, name: canonical)
            // The diarizer is relabelling the lines; the name is given on its lines when it finishes.
            if library.phases[meetingID] == .diarizing {
                finisher.diarizationEdits.record(edit, for: meetingID)
                return "\"\(title)\" is still telling voices apart; \(speaker) will be named \(canonical) when it is done."
            }
        }
        let before = library.meetings[index]
        var meeting = before
        let message = try edit.apply(to: &meeting)
        library.meetings[index] = meeting
        guard library.persistNow(meeting) else { throw MeetingEdit.Failure.invalid("Chrupio couldn't save the change; the disk may be full.") }
        if case .assignSpeaker = edit {
            environment?.learnAssignment(edit, before: before)
            // A running summary read the old labels; it is redone when it lands. A summary the user edited is kept.
            let edited = meeting.summary?.isEdited == true
            if summaries.namesChanged(meetingID) { return message + " Rewriting the summary." }
            return edited ? message + " The edited summary was kept; the name was changed in its text." : message
        }
        return message
    }

    /// Edits sent by `chrupio-mcp` through the local API.
    public func applyRemoteEdit(_ request: LocalAPI.EditRequest) -> (status: Int, response: LocalAPI.EditResponse) {
        guard library.meeting(request.id) != nil else {
            return (404, LocalAPI.EditResponse(ok: false, message: "Chrupio has no meeting with id \(request.id.uuidString)."))
        }
        do {
            return (200, LocalAPI.EditResponse(ok: true, message: try apply(request.edit, to: request.id)))
        } catch {
            return (422, LocalAPI.EditResponse(ok: false, message: error.localizedDescription))
        }
    }

    /// Folds `sourceID` into `targetID` (transcripts by time, attendees, notes and audio), deletes the source and
    /// writes the target's summary again. The source and its audio stay until the combined meeting is on disk; any
    /// earlier failure puts the target back, and `lastError` says why.
    public func merge(_ sourceID: UUID, into targetID: UUID) {
        guard let environment, sourceID != targetID, let title = library.meeting(sourceID)?.title,
              library.meeting(targetID) != nil else { return }
        let ids = [sourceID, targetID]
        func fail(_ reason: String) { library.lastError = "Couldn't merge \"\(title)\": \(reason)" }
        guard !ids.contains(where: { environment.isBusy($0) }) else { return fail("a meeting is still being processed.") }
        // Saving adds edits made outside the app, so both are read again afterwards.
        guard !ids.contains(where: { library.hasSaveInProgress($0) }),
              ids.allSatisfy({ id in library.meeting(id).map { library.persistNow($0) } ?? false }),
              let source = library.meeting(sourceID), let target = library.meeting(targetID) else {
            return fail("the meetings could not be saved first.")
        }
        guard source.summary?.isEdited != true, target.summary?.isEdited != true else {
            return fail("one of them has an edited summary.")
        }
        let (merged, targetShift, sourceShift) = MeetingMerge.merged(source, into: target)
        let undo: () -> Void
        do {
            undo = try library.store.copyAudio(from: sourceID, into: targetID, targetShift: targetShift, sourceShift: sourceShift)
        } catch {
            return fail(error.localizedDescription)
        }
        guard ids.allSatisfy({ library.isFileUnchanged($0) }), let index = library.index(of: targetID) else {
            undo()
            return fail("a meeting changed during the merge. Try again.")
        }
        // An old request must not delete the combined audio.
        ids.forEach { library.cancelAudioDeletion(of: $0) }
        // In memory first, so an outside edit this save finds is added to the combined meeting.
        library.meetings[index] = merged
        guard library.persistNow(merged) else {
            // Nothing was written; a retry of this save must write the old target.
            library.meetings[index] = target
            undo()
            return fail("the combined meeting could not be saved.")
        }
        if library.isFileUnchanged(sourceID) {
            CoreLog.coordinator.info("merged \(sourceID, privacy: .public) into \(targetID, privacy: .public)")
            environment.delete(source)
        } else {
            fail("it changed during the merge, so both meetings were kept.")
        }
        summaries.summarize(targetID, force: true)
    }
}

extension Meeting {
    /// The summary failure, when `error` shows something else (or nothing).
    public var separateSummaryError: String? { summaryError == error ? nil : summaryError }
}
