import Foundation

/// Notices a browser that had the extension running without a word from it. Fed from the app's timer.
public struct ExtensionSilenceWatch: Sendable {
    /// The extension pings every 30 s; two minutes covers a slow browser start and a suspended worker.
    public static let grace: TimeInterval = 120
    /// A longer gap between ticks means the Mac slept; the extension needs its time again after waking.
    public static let longestTickGap: TimeInterval = 30

    private var waitingSince: Date?
    private var lastTick: Date?

    public init() {}

    /// True once `browserRunning` and not `connected` held for `grace`. `connectedBefore` is false for a user who
    /// never loaded the extension: silence is then expected.
    public mutating func tick(now: Date, browserRunning: Bool, connected: Bool, connectedBefore: Bool) -> Bool {
        if let lastTick, now.timeIntervalSince(lastTick) > Self.longestTickGap { waitingSince = nil }
        lastTick = now
        guard browserRunning, connectedBefore, !connected else {
            waitingSince = nil
            return false
        }
        let since = waitingSince ?? now
        waitingSince = since
        return now.timeIntervalSince(since) >= Self.grace
    }

    /// The bundle identifiers of the Chromium-family browsers Chrupio registers its helper with (see
    /// NativeMessagingHost.browserFolders), in the same order.
    public static let browserBundleIDs = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary", "org.chromium.Chromium",
        "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "company.thebrowser.Browser",
    ]

    /// Which browsers hold the extension, learned from which ones ran each time it connected: the ones common to
    /// every time, so a second browser that only sometimes runs drops out. Empty until the extension connects.
    public static func browsersWithExtension(previous: [String], runningAtHello: [String]) -> [String] {
        let running = browserBundleIDs.filter(runningAtHello.contains)
        let common = previous.filter(running.contains)
        return common.isEmpty ? (running.isEmpty ? previous : running) : common
    }
}
