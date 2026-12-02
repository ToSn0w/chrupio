import AppKit
@preconcurrency import AVFoundation
import Foundation
import Observation
import ChrupioCore
import ServiceManagement
import SwiftUI
import os
import UserNotifications

private let notifierLog = Logger(subsystem: "Chrupio", category: "notifications")

enum Notifier {
    /// Asks only while undecided: once the user (or macOS) has answered, asking again fails with
    /// "Notifications are not allowed" on every launch and never shows the prompt.
    static func requestAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else {
                notifierLog.info("notification authorization: \(settings.authorizationStatus.rawValue, privacy: .public), alerts: \(settings.alertSetting.rawValue, privacy: .public)")
                return
            }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error { notifierLog.error("notification authorization failed: \(error.localizedDescription, privacy: .public)") }
                else { notifierLog.info("notification authorization granted: \(granted, privacy: .public)") }
            }
        }
    }

    /// True when the user turned Chrupio's notifications off in System Settings.
    static func isDenied() async -> Bool {
        // UNUserNotificationCenter throws in a bare binary (debug snapshots), which has no bundle.
        guard Bundle.main.bundleIdentifier != nil else { return false }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? "com.chrupio.app"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The one notification about the Chrome extension; clicking it opens Settings > Meetings.
    static let extensionAttentionID = "extension-attention"

    /// The `userInfo` key for the meeting a notification is about; clicking it selects that meeting.
    static let meetingIDKey = "meetingID"

    /// - Parameter identifier: lets a later `remove` take the notification back; a fresh one by default.
    static func post(title: String, body: String, enabled: Bool, identifier: String = UUID().uuidString, meetingID: UUID? = nil) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let meetingID { content.userInfo = [meetingIDKey: meetingID.uuidString] }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { notifierLog.error("couldn't post \"\(title)\": \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Takes back a notification that no longer applies.
    static func remove(identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }
}

/// Shows notifications while Chrupio is frontmost and opens the main window when one is clicked.
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationResponder()

    /// Call once at launch, before any notification can be clicked.
    static func install() {
        // UNUserNotificationCenter throws in a bare binary (debug snapshots), which has no bundle.
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = shared
    }

    /// Without this macOS drops a notification posted while one of Chrupio's windows is frontmost, warnings included.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        let named = (request.content.userInfo[Notifier.meetingIDKey] as? String).flatMap(UUID.init(uuidString:))
        let identifier = request.identifier
        await MainActor.run {
            if identifier == Notifier.extensionAttentionID {
                SettingsOpener.open(.meetings)
            } else {
                MainWindowOpener.notificationClicked(meetingID: named, identifier: identifier)
            }
        }
    }
}

/// Opens the main window from code that has no SwiftUI environment: the app delegate and the notification responder.
@MainActor
enum MainWindowOpener {
    /// SwiftUI's own action, kept by the menu bar label, which exists from launch. Only it can create the window when
    /// the app started without one.
    static var openWindow: OpenWindowAction? {
        didSet { applyPendingClick() }
    }

    /// A notification clicked before the app could act on it: a click that launched the app arrives before the
    /// library is read and before the menu bar label has handed over `openWindow`.
    private static var pendingClick: (meetingID: UUID?, identifier: String)?

    static func open(selecting meetingID: UUID? = nil) {
        if let meetingID { MainWindowSelection.shared.meetingID = meetingID }
        NSApp.activate()
        if let openWindow {
            openWindow(id: "main")
        } else if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    static func notificationClicked(meetingID: UUID?, identifier: String) {
        pendingClick = (meetingID, identifier)
        applyPendingClick()
    }

    /// Opens the window for a kept click once the meetings are loaded and the window can be created. Called when
    /// either becomes true.
    static func applyPendingClick() {
        guard let click = pendingClick, openWindow != nil, MeetingCoordinator.shared.libraryLoaded else { return }
        pendingClick = nil
        // Notifications about one meeting (a lost track) carry its id inside their identifier.
        let meetings = MeetingCoordinator.shared.meetings
        let id = click.meetingID ?? meetings.first { click.identifier.localizedCaseInsensitiveContains($0.id.uuidString) }?.id
        open(selecting: id.flatMap { id in meetings.contains { $0.id == id } ? id : nil })
    }
}

/// Opens Settings on one tab from code that has no SwiftUI environment, and from the menu bar panel.
@MainActor
@Observable
final class SettingsOpener {
    static let shared = SettingsOpener()

    /// The tab Settings should show next; Settings takes it and clears it.
    var requestedTab: SettingsView.Tab?
    /// SwiftUI's own action, kept by the menu bar label like `MainWindowOpener.openWindow`.
    @ObservationIgnored var openSettings: OpenSettingsAction? {
        didSet {
            guard openSettings != nil, opensWhenReady else { return }
            opensWhenReady = false
            show()
        }
    }
    /// A request made before the action existed (a notification click that launched the app).
    @ObservationIgnored private var opensWhenReady = false

    static func open(_ tab: SettingsView.Tab) {
        shared.requestedTab = tab
        shared.show()
    }

    private func show() {
        guard let openSettings else {
            opensWhenReady = true
            return
        }
        NSApp.activate()
        openSettings()
    }
}

/// `Notifier` for the Core schedulers: ordinary notifications follow the Notifications setting.
@MainActor
final class AppNotifier: MeetingNotifying {
    func post(title: String, body: String, important: Bool, identifier: String?) {
        post(title: title, body: body, important: important, identifier: identifier, meetingID: nil)
    }

    func post(title: String, body: String, important: Bool, identifier: String?, meetingID: UUID?) {
        Notifier.post(title: title, body: body, enabled: important || AppSettings.shared.notify,
                      identifier: identifier ?? UUID().uuidString, meetingID: meetingID)
    }

    func remove(identifier: String) { Notifier.remove(identifier: identifier) }
}

enum Permissions {
    /// A snapshot shows every permission granted rather than this Mac's state.
    static var microphoneStatus: AVAuthorizationStatus {
        DebugSnapshot.directory != nil ? .authorized : AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static var accessibilityTrusted: Bool {
        if DebugSnapshot.directory != nil { return true }
        let trusted = ZoomMonitor.isAccessibilityTrusted
        // Granted: forget that the dialog was shown, so after a later reset of permissions macOS's dialog comes first again.
        if trusted, UserDefaults.standard.bool(forKey: accessibilityPromptShownKey) {
            UserDefaults.standard.removeObject(forKey: accessibilityPromptShownKey)
        }
        return trusted
    }

    private static let accessibilityPromptShownKey = "accessibilityPromptShown"

    static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Asks for Accessibility. The first time, only macOS's own dialog, which has a button to System Settings. macOS
    /// shows that dialog once per app, so every later time this opens the privacy pane, where Chrupio is then listed.
    /// Doing both at once put the dialog on top of the pane.
    static func requestAccessibility() {
        let key = accessibilityPromptShownKey
        if UserDefaults.standard.bool(forKey: key) {
            openPrivacyPane("Privacy_Accessibility")
        } else {
            UserDefaults.standard.set(true, forKey: key)
            ZoomMonitor.promptForAccessibility()
        }
    }

    static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    static var launchesAtLogin: Bool {
        DebugSnapshot.directory != nil || [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    }

    /// Registered, but macOS won't open Chrupio at login until the user turns it on in Login Items.
    static var loginItemNeedsApproval: Bool {
        DebugSnapshot.directory == nil && SMAppService.mainApp.status == .requiresApproval
    }

    static let loginItemApprovalNote = "Turn on Chrupio in System Settings > General > Login Items."

    /// Returns a message when the user still has to act in System Settings.
    @discardableResult
    static func setLaunchAtLogin(_ enabled: Bool) throws -> String? {
        guard enabled else {
            try SMAppService.mainApp.unregister()
            return nil
        }
        let path = Bundle.main.bundlePath
        guard path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/") else {
            throw LoginItemError.notInApplications
        }
        try SMAppService.mainApp.register()
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return loginItemApprovalNote
        }
        return nil
    }

    enum LoginItemError: LocalizedError {
        case notInApplications
        var errorDescription: String? { "Move Chrupio to the Applications folder first." }
    }
}

/// The folder the user loads in Chrome, as every piece of guidance shows it. Starts as the folder in Documents and
/// becomes the one actually written once a write has run.
@MainActor
@Observable
final class ExtensionFolder {
    static let shared = ExtensionFolder()

    private(set) var placement = ExtensionPackage.expectedPlacement(documents: ChromeExtensionInstaller.documents, support: AppPaths.support)
    /// The old Desktop copy exists. Looked up with each write, not in a view body: it is a read in another folder.
    private(set) var hasLegacyDesktopCopy = ExtensionPackage.hasLegacyDesktopCopy()

    /// The path for Cmd+Shift+G. A snapshot's home is temporary, so it shows where the app keeps the folder.
    var displayPath: String {
        DebugSnapshot.directory != nil ? "~/Documents/\(ExtensionPackage.documentsParentName)/\(ExtensionPackage.documentsFolderName)"
            : placement.folder.path
    }

    /// The folder inside a sentence: with `~` for the home folder.
    var shortPath: String { DebugSnapshot.directory != nil ? displayPath : UserHome.display(placement.folder.path) }

    /// Shown above the path while the copy could not go to Documents.
    var fallbackNote: String? { placement.inDocuments ? nil : ExtensionLoadGuide.documentsFallbackNote }

    /// Writes the folder when it is missing or out of date and returns where it is. Called at launch, each time the
    /// load steps appear, and before a button hands the folder to Finder, Chrome or the pasteboard.
    @discardableResult
    func refresh() async throws -> ExtensionPackage.Placement {
        // A debug snapshot never writes outside its own folders.
        guard DebugSnapshot.directory == nil else { return placement }
        let written = try await ChromeExtensionInstaller.place()
        placement = written
        hasLegacyDesktopCopy = ExtensionPackage.hasLegacyDesktopCopy()
        return written
    }

    func refreshInBackground() {
        Task { _ = try? await refresh() }
    }
}

/// Keeps an unpacked copy of the bundled Chrome extension in Documents/Chrupio for chrome://extensions > Load unpacked.
enum ChromeExtensionInstaller {
    static var bundledURL: URL? { Bundle.main.url(forResource: "ChromeExtension", withExtension: nil) }

    static var bundledVersion: String? { bundledURL.flatMap(ExtensionPackage.version(in:)) }

    /// The user's Documents folder, asked from macOS: it can be somewhere other than ~/Documents. A snapshot uses its
    /// fake home.
    static var documents: URL? {
        DebugSnapshot.directory != nil ? UserHome.url.appendingPathComponent("Documents", isDirectory: true) : ExtensionPackage.userDocuments
    }

    /// One write at a time, and never on the main thread: the first write to Documents waits for the user to answer
    /// macOS's question about the Documents folder.
    private static let queue = DispatchQueue(label: "chrupio.extension-folder", qos: .utility)

    static func place() async throws -> ExtensionPackage.Placement {
        guard let source = bundledURL else { throw CocoaError(.fileNoSuchFile) }
        let documents = documents, support = AppPaths.support
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try ExtensionPackage.place(from: source, documents: documents, support: support) })
            }
        }
    }

    /// Set when the old Desktop copy exists. Chrome's profile files are read only then: macOS shows a
    /// "Data Access Blocked" alert when an app opens another app's files, and a new user has no old copy to find.
    @MainActor
    static var movedFolderNotice: String? {
        guard ExtensionPackage.hasLegacyDesktopCopy() else { return nil }
        return ExtensionLoadGuide.movedFolderNotice(profileLoadsLegacy: ExtensionPackage.anyProfileLoadsLegacyCopy(),
                                                    legacyExists: true, folder: ExtensionFolder.shared.shortPath)
    }

    /// Names of the Chrome profiles that don't load the extension. Reads files: call it off the main thread, never
    /// from a view body.
    static func profilesWithoutExtension() -> [String] {
        // Deliberately only with the old Desktop copy present: this reads Chrome's profile files, and a new install must never get macOS's data-access alert for it.
        guard ExtensionPackage.hasLegacyDesktopCopy(), FileManager.default.fileExists(atPath: ExtensionPackage.chromeFolder.path) else { return [] }
        return ExtensionPackage.chromeProfilesWithoutExtension()
    }

    /// Makes sure the folder exists, then puts its path on the pasteboard for Cmd+Shift+G in Chrome's picker.
    @MainActor
    static func copyFolderPath() async throws {
        let folder = try await ExtensionFolder.shared.refresh().folder
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(folder.path, forType: .string)
    }

    @MainActor
    static func showInFinder() async throws {
        NSWorkspace.shared.activateFileViewerSelecting([try await ExtensionFolder.shared.refresh().folder])
    }

    /// Opens chrome://extensions in Chrome. Writes the folder first so it is ready to load.
    @MainActor
    static func openExtensionsPage() async throws {
        try await ExtensionFolder.shared.refresh()
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let extensions = URL(string: "chrome://extensions") else { throw ChromeError.notInstalled }
        _ = try await NSWorkspace.shared.open([extensions], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }

    enum ChromeError: LocalizedError {
        case notInstalled
        var errorDescription: String? { "Google Chrome isn't installed on this Mac. Install it, then try again." }
    }
}

/// Downloads whisper models into Application Support with progress.
@MainActor
@Observable
final class ModelDownloader: NSObject {
    static let shared = ModelDownloader()

    /// Fraction received, per model name, while it downloads. Always `bytes.completed / bytes.total`, so the bar and
    /// the text beside it can't disagree.
    private(set) var progress: [String: Double] = [:]
    private(set) var errors: [String: String] = [:]
    /// Bytes received and the model's pinned size, per model name, from the moment the download starts.
    private(set) var bytes: [String: (completed: Int64, total: Int64)] = [:]
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var observations: [String: NSKeyValueObservation] = [:]

    func isDownloading(_ model: WhisperModel) -> Bool { tasks[model.name] != nil }

    func download(_ model: WhisperModel) {
        guard tasks[model.name] == nil else { return }
        let name = model.name
        let destination = model.localURL
        let pin = model.pin
        errors[name] = nil
        progress[name] = 0
        bytes[name] = (0, pin.bytes)
        let task = URLSession.shared.downloadTask(with: model.downloadURL) { location, response, error in
            var failure: String?
            if let error = error as? URLError, error.code == .cancelled {
                failure = nil
            } else if let error {
                failure = error.localizedDescription
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                failure = "HTTP \(http.statusCode)"
            } else if let location {
                do {
                    // Still inside the completion handler: the temporary file is valid until it returns.
                    // A wrong size or checksum deletes it and leaves any model already in place alone.
                    try ModelVerifier.install(location, to: destination, pin: pin)
                } catch {
                    failure = error.localizedDescription
                }
            }
            Task { @MainActor in ModelDownloader.shared.finish(name, error: failure) }
        }
        // The task's own byte count against the pinned size. `task.progress` does not count bytes: it has 100 units,
        // 5 of them done before the first byte arrives, which read as "5% · 0/0 MB".
        observations[name] = task.observe(\.countOfBytesReceived) { task, _ in
            let received = task.countOfBytesReceived
            Task { @MainActor in ModelDownloader.shared.received(received, of: pin.bytes, for: name, task: task) }
        }
        tasks[name] = task
        task.resume()
    }

    func cancel(_ model: WhisperModel) {
        tasks[model.name]?.cancel()
    }

    private func received(_ count: Int64, of total: Int64, for name: String, task: URLSessionDownloadTask) {
        // A late update from a finished or replaced download must not bring its progress back.
        guard tasks[name] === task, total > 0 else { return }
        let completed = min(max(0, count), total)
        bytes[name] = (completed, total)
        progress[name] = Double(completed) / Double(total)
    }

    private func finish(_ name: String, error: String?) {
        tasks[name] = nil
        observations[name] = nil
        progress[name] = nil
        bytes[name] = nil
        errors[name] = error
    }
}
