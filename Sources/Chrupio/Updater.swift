import AppKit
import ChrupioCore
import Observation

/// Tells the user about a newer release and how to install it; it never downloads or installs one. Checks at launch and
/// once a day, or an hour later when that check failed. Off for `swift run`, snapshots and self-tests, which must not
/// touch the network.
@MainActor @Observable
final class Updater {
    static let shared = Updater()

    /// False until the app has started, while any check is running, and while the user's check shows its alert.
    var canCheckForUpdates: Bool { daily != nil && !isChecking && !userCheckActive }
    /// A check found this newer build; the menu bar panel shows it.
    private(set) var availableRelease: ReleaseCheck.Release?

    /// A request is on its way; only one runs at a time.
    private var isChecking = false
    /// From the user's click until the alert with the answer is closed.
    private var userCheckActive = false
    private var daily: Task<Void, Never>?

    static var isConfigured: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    func start() {
        guard daily == nil, Self.isConfigured, DebugSnapshot.directory == nil, SelfTest.seconds == nil else { return }
        daily = Task {
            while !Task.isCancelled {
                let outcome = await backgroundCheck()
                try? await Task.sleep(for: ReleaseCheck.nextCheckDelay(after: outcome))
            }
        }
    }

    /// Stays quiet when it fails.
    private func backgroundCheck() async -> ReleaseCheck.BackgroundOutcome {
        guard !isChecking, !userCheckActive else { return .skipped }
        do {
            _ = try await check()
            return .succeeded
        } catch {
            return .failed
        }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        userCheckActive = true
        Task {
            do {
                if let release = try await check() {
                    present { self.showUpdate(release) }
                } else {
                    present { self.showMessage("Chrupio is up to date", "You have version \(Bundle.main.versionAndBuild).") }
                }
            } catch {
                present {
                    self.showMessage("Couldn't check for updates",
                                     "Chrupio couldn't check GitHub. Try again later, or look at github.com/ToSn0w/chrupio/releases.")
                }
            }
        }
    }

    /// Opens the alert from a run-loop timer, never from a Task: a Task is a job on the main queue, which runs nothing
    /// else until the alert closes. Meeting checks and the watchdog's pings would stop. Default mode, so it waits
    /// until an open menu or panel closes.
    private func present(_ showAlert: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                showAlert()
                self?.userCheckActive = false
            }
        }
        RunLoop.main.add(timer, forMode: .default)
    }

    private func check() async throws -> ReleaseCheck.Release? {
        isChecking = true
        defer { isChecking = false }
        let session = URLSession(configuration: ReleaseCheck.sessionConfiguration())
        // Also ends a download that was stopped at the size limit.
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: ReleaseCheck.request())
        let body = try await ReleaseCheck.read(bytes)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        availableRelease = try ReleaseCheck.newerRelease(status: status, body: body, currentBuild: Bundle.main.buildNumber)
        return availableRelease
    }

    private func showUpdate(_ release: ReleaseCheck.Release) {
        let alert = NSAlert()
        alert.messageText = "A new build of Chrupio \(release.version) is available"
        alert.informativeText = """
            You have build \(Bundle.main.buildNumber ?? "unknown"); the new one is build \(String(release.build)). To update, \
            finish any recording, then paste this command into Terminal. It builds the new one on this Mac:

            \(ReleaseCheck.installCommand)

            Afterwards, reload the Chrupio extension in chrome://extensions. macOS may ask for permissions again.
            """
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Release Notes")
        alert.addButton(withTitle: "Later")
        // Otherwise an open alert blocks quitting, logging out and install.sh's quit request.
        alert.window.preventsApplicationTerminationWhenModal = false
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ReleaseCheck.installCommand, forType: .string)
        case .alertSecondButtonReturn:
            if let page = ReleaseCheck.releasePage(release) { NSWorkspace.shared.open(page) }
        default:
            break
        }
    }

    private func showMessage(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        // Otherwise an open alert blocks quitting, logging out and install.sh's quit request.
        alert.window.preventsApplicationTerminationWhenModal = false
        NSApp.activate()
        alert.runModal()
    }
}
