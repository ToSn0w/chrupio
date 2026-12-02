import Foundation
import Observation

/// Blocks the calls the user stopped, saves the blocks, then stops the recorder. A slow or failed save
/// doesn't prevent the stop. It's retried on each tick, and the user is warned.
@MainActor
@Observable
public final class StopKeeper {
    /// Whether anything is blocked. Views read this, so it changes only when its value does.
    public private(set) var isActive = false
    /// How the first blocked open call matches Stop. Like `isActive`, it changes only when its value does.
    private var openMatch: StopBlocks.Match?

    @ObservationIgnored public private(set) var blocks = StopBlocks()
    @ObservationIgnored public weak var notifier: MeetingNotifying?
    @ObservationIgnored private let saveWait: TimeInterval
    @ObservationIgnored private let write: @Sendable (StopBlocks.Saved?) throws -> Void
    /// Writes run here, so a stuck disk doesn't hold the main thread or a Swift concurrency thread.
    @ObservationIgnored private let queue = DispatchQueue(label: "Chrupio.stop-blocks", qos: .userInitiated)
    /// The current write; true when it worked. Only one runs at a time, so the newest state is always saved last.
    @ObservationIgnored private var writing: Task<Bool, Never>?
    /// The newest state isn't saved, and no write has started for it.
    @ObservationIgnored private var unsaved = false
    @ObservationIgnored private var warned = false
    /// The recording Stop is ending.
    @ObservationIgnored private var stopping: UUID?

    private static let warningID = "stop-not-saved"

    public init(saveWait: TimeInterval = 1,
                write: @escaping @Sendable (StopBlocks.Saved?) throws -> Void = { try StopFile.write($0) }) {
        self.saveWait = saveWait
        self.write = write
    }

    /// Takes over what was saved. Call it before anything can record.
    public func load(_ loaded: StopFile.Loaded, now: Date = Date()) {
        switch loaded {
        case .blocks(let saved):
            blocks = StopBlocks(saved: saved)
            if blocks.expire(now: now) { save() }
        case .damaged:
            notifier?.post(title: "Stopped calls were lost",
                           body: "Chrupio couldn't read the calls you stopped, so it might record one again. Press Stop again if it does. Start still works.",
                           important: true)
            save()
        }
        updateActive()
    }

    /// For the user's Stop and the silence and 4-hour limits. Sleep, quitting and normal call ends use `RecordingController.stop`.
    public func stop(_ recorder: RecordingController, meeting: Meeting?, visible: [MeetingCandidate], now: Date = Date()) {
        guard let recording = recorder.recording, recording.meetingID != stopping else { return }
        let id = recording.meetingID
        stopping = id
        blocks.stop(Self.calls(recordedKey: recording.sourceKey, meeting: meeting, visible: visible), now: now)
        updateActive()
        guard blocks.saved != nil else {
            recorder.stop(requestedAt: now)
            return
        }
        save()
        Task {
            await waitForSave()
            // Sleep or quitting may have stopped it already, and a new recording may be running.
            guard recorder.recording?.meetingID == id else { return }
            recorder.stop(requestedAt: now)
        }
    }

    /// True until the recording Stop is ending has ended. This includes a recorder that's still starting.
    public func isStopping(_ recorder: RecordingController) -> Bool {
        stopping != nil && recorder.recording?.meetingID == stopping
    }

    /// The 2 s check. `closedApps` is used only while something is blocked.
    public func tick(candidates: [MeetingCandidate], now: Date, uptime: TimeInterval, closedApps: () -> ClosedApps) {
        if blocks.saved != nil {
            let closed = closedApps()
            if blocks.check(browsersClosed: closed.browsers, zoomClosed: closed.zoom, now: now, uptime: uptime) { save() }
        }
        writeIfNeeded()
        updateActive()
        var match: StopBlocks.Match?
        for call in candidates where match == nil { match = blocks.match(call) }
        if match != openMatch { openMatch = match }
    }

    /// Why the open call isn't being recorded. Nil when there's nothing to say.
    public func note(autoRecord: Bool, isRecording: Bool) -> String? {
        guard autoRecord, !isRecording else { return nil }
        switch openMatch {
        case .same: return "Not recording this call because it was stopped. Press Start to record."
        case .unclear: return "Not recording because this might be the call you stopped. Press Start to record."
        case nil: return nil
        }
    }

    /// Waits for the newest state to be saved, a write to fail, or `saveWait` to pass. It doesn't block the main thread.
    public func waitForSave() async {
        writeIfNeeded()
        do { try await Deadline.run(seconds: saveWait) { await self.finishWrites() } } catch { warnIfUnsaved() }
    }

    /// The open calls and the recorded one. The recorded call may be missing for a moment. Nil key: no call details.
    static func calls(recordedKey: String?, meeting: Meeting?, visible: [MeetingCandidate]) -> [MeetingCandidate] {
        guard let recordedKey else { return visible }
        // If nothing says which call it was, it's unclear.
        var recorded = visible.first { $0.key == recordedKey }
            ?? MeetingCandidate(key: recordedKey, platform: meeting?.platform ?? .other)
        recorded.url = recorded.url ?? meeting?.url
        return visible.filter { $0.key != recordedKey } + [recorded]
    }

    private func updateActive() {
        let active = blocks.saved != nil
        if active != isActive { isActive = active }
    }

    private func save() {
        unsaved = true
        writeIfNeeded()
    }

    private func writeIfNeeded() {
        guard unsaved, writing == nil else { return }
        unsaved = false
        let saved = blocks.saved, write = write, queue = queue
        writing = Task {
            let failure = await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
                queue.async {
                    do {
                        try write(saved)
                        done.resume(returning: nil)
                    } catch {
                        done.resume(returning: error.localizedDescription)
                    }
                }
            }
            return finishWrite(failure)
        }
    }

    private func finishWrite(_ failure: String?) -> Bool {
        writing = nil
        if let failure {
            CoreLog.coordinator.error("can't save the stopped calls: \(failure, privacy: .public)")
            // The next tick tries again.
            unsaved = true
            warnIfUnsaved()
            return false
        }
        if unsaved {
            writeIfNeeded()
        } else if warned {
            warned = false
            notifier?.remove(identifier: Self.warningID)
        }
        return true
    }

    private func finishWrites() async {
        while let current = writing, await current.value {}
    }

    private func warnIfUnsaved() {
        // Removing an ended block can wait: if it isn't saved, the block ends again after reopening.
        guard unsaved || writing != nil, blocks.saved != nil, !warned else { return }
        warned = true
        notifier?.post(title: "Stop isn't saved yet",
                       body: "If Chrupio closes now, it might record a call you stopped. It keeps trying to save.",
                       important: true, identifier: Self.warningID)
    }
}
