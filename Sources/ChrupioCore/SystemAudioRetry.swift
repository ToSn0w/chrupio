import Foundation

/// Whether call audio that failed to start may be tried again, and when.
struct SystemAudioRetry: Sendable {
    static let delays: [TimeInterval] = [4, 10, 30]
    /// A failure that took this long may have waited for macOS's prompt.
    static let promptAfter: TimeInterval = 2

    private(set) var error: String?
    private var used = 0
    /// Cleared before a start begins, so two never run at once.
    private var next: Date?

    /// The app can't read this permission, so it doesn't retry a failed tap creation or a slow failure. Neither rule
    /// proves that no prompt was shown; the number of `delays` is the firm limit.
    mutating func failed(_ failure: Error, took: TimeInterval, at now: Date) {
        error = failure.localizedDescription
        let creatingTap = if case AudioRecorderError.coreAudio("AudioHardwareCreateProcessTap", _) = failure { true } else { false }
        guard !creatingTap, took < Self.promptAfter, used < Self.delays.count else { return }
        next = now.addingTimeInterval(Self.delays[used])
        used += 1
    }

    mutating func succeeded() {
        error = nil
        next = nil
    }

    /// True once when a start is due. The caller then starts call audio and reports how it went.
    mutating func takeIfDue(now: Date) -> Bool {
        guard let next, now >= next else { return false }
        self.next = nil
        return true
    }
}
