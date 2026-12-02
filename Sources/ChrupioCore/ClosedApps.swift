import AppKit
import Foundation

/// Which apps are confirmed closed. False means open or unknown.
public struct ClosedApps: Equatable, Sendable {
    /// A running app as macOS lists it.
    public struct App: Sendable {
        public var pid: pid_t
        public var bundleID: String?
        public var name: String?
        public var path: String?
    }

    public var browsers: Bool
    public var zoom: Bool

    private static let browserNames = ["google chrome", "chromium", "brave browser", "microsoft edge", "vivaldi", "arc.app"]

    @MainActor
    public static func current() -> ClosedApps {
        check(NSWorkspace.shared.runningApplications.map {
            App(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName,
                path: $0.executableURL?.path ?? $0.bundleURL?.path)
        }, ownPID: ProcessInfo.processInfo.processIdentifier)
    }

    static func check(_ apps: [App], ownPID: pid_t) -> ClosedApps {
        // A list without Chrupio itself isn't complete.
        var closed = ClosedApps(browsers: apps.contains { $0.pid == ownPID }, zoom: apps.contains { $0.pid == ownPID })
        for app in apps where app.pid != ownPID {
            if let id = app.bundleID {
                // Other release channels and installed web apps add ".something" to the browser's ID.
                if ExtensionSilenceWatch.browserBundleIDs.contains(where: { matches(id, $0) }) { closed.browsers = false }
                if matches(id, "us.zoom") { closed.zoom = false }
                continue
            }
            let text = [app.name, app.path].compactMap { $0 }.joined(separator: " ").lowercased()
            if text.isEmpty || browserNames.contains(where: { text.contains($0) }) { closed.browsers = false }
            if text.isEmpty || text.contains("zoom.us") { closed.zoom = false }
        }
        return closed
    }

    private static func matches(_ id: String, _ known: String) -> Bool {
        let id = id.lowercased(), known = known.lowercased()
        return id == known || id.hasPrefix(known + ".")
    }
}
