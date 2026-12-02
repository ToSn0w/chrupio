import Foundation
import OSLog
import ChrupioCore

private let log = Logger(subsystem: "Chrupio", category: "native-messaging")

/// Registers the bundled `chrupio-mcp` as the native messaging host the Chrome extension gets its token from.
enum NativeMessagingInstaller {
    /// True when the app runs from /Applications or ~/Applications: not from a mounted disk image, an App
    /// Translocation path, Downloads or a `.build` folder.
    static var isStableInstall: Bool { InstallLocation.refusal(bundleURL: Bundle.main.bundleURL) == nil }

    /// Called at every launch, so a moved or updated app and a browser installed since are picked up. Off the main
    /// thread; a failure only means the extension keeps showing that it can't reach the app.
    static func installInBackground() {
        // A debug snapshot never writes outside its own folders.
        guard DebugSnapshot.directory == nil else { return }
        // A manifest names this copy's path. From a disk image, a translocated copy or a build folder that path
        // soon stops existing, so the manifests of an installed copy stay as they are.
        guard isStableInstall else {
            log.info("not in Applications: native messaging manifests left alone")
            return
        }
        let host = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("chrupio-mcp")
        Task.detached(priority: .utility) {
            // A manifest naming a missing program would make every browser report a broken host.
            guard FileManager.default.isExecutableFile(atPath: host.path) else { return }
            let applicationSupport = UserHome.url.appendingPathComponent("Library/Application Support", isDirectory: true)
            let written = NativeMessagingHost.installManifests(hostPath: host.path, applicationSupport: applicationSupport)
            for file in written { log.info("wrote native messaging manifest \(file.path, privacy: .public)") }
        }
    }
}
