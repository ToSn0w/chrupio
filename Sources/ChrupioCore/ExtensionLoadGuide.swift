import Foundation

/// Copy for loading the unpacked Chrome extension and for telling the user when it stopped working. Shared by
/// onboarding, Settings > Meetings, the menu bar panel and the notification.
public enum ExtensionLoadGuide {
    /// The five steps. `inDocuments` adds the way through Chrome's file dialog, which shows Documents in its sidebar.
    public static func steps(folderName: String = ExtensionPackage.documentsFolderName, inDocuments: Bool = true) -> [String] {
        [
            "Open chrome://extensions in Chrome.",
            "Turn on Developer mode (top right).",
            "Click Load unpacked.",
            inDocuments ? "Open Documents, then \(ExtensionPackage.documentsParentName). Or press Cmd+Shift+G and paste the folder path."
                : "Press Cmd+Shift+G and paste the folder path.",
            "Select the \(folderName) folder and click Select.",
        ]
    }

    public static let connectedNote = "When it works, Chrupio shows the extension as Connected within 30 seconds."

    public static let developerModeNote = "Chrome shows a notice about Developer mode extensions. That is expected for extensions loaded this way. Chrome loads the extension from this folder, so leave it where it is. Chrupio updates it for you."

    /// Shown with the folder path while the copy is in Application Support because Documents could not be written.
    public static let documentsFallbackNote = "Chrupio could not write to your Documents folder, so the extension is in the folder below. To keep it in Documents, turn on Documents Folder for Chrupio in System Settings > Privacy & Security > Files and Folders."

    /// Shown when a Chrome profile still loads the old Desktop copy, or that copy still exists. `folder` is the folder
    /// to load instead, as shown to the user.
    public static func movedFolderNotice(profileLoadsLegacy: Bool, legacyExists: Bool, folder: String) -> String? {
        let fix = "In chrome://extensions, remove Chrupio Companion, then load \(folder) with the steps below. After that, delete the \"\(ExtensionPackage.legacyFolderName)\" folder from your Desktop."
        if profileLoadsLegacy {
            return "The extension folder moved to \(folder). Chrome still loads the old copy on your Desktop, and that copy no longer gets updates. " + fix
        }
        if legacyExists {
            return "The extension folder moved to \(folder). The old copy on your Desktop no longer gets updates. If Chrome loads it, " + fix.prefix(1).lowercased() + fix.dropFirst()
        }
        return nil
    }

    // MARK: - The extension is not doing its job

    public static let attentionTitle = "Chrupio's Chrome extension needs attention"
    /// The line in the menu bar panel, next to the Fix extension button.
    public static let attentionLine = "The Chrome extension needs attention."
    public static let attentionButton = "Fix extension"

    /// Chrome runs a copy this version refuses. Reloading only helps when Chrome loads the folder Chrupio updates, and
    /// the app can't tell which folder that is, so the second step covers a copy loaded from anywhere else.
    /// With the old Desktop copy present, that copy is the likely one and reloading it changes nothing.
    public static func refusedCopyNote(folder: String, legacyExists: Bool) -> String {
        let start = "Chrome runs a copy of the Chrupio extension that this version does not accept. "
        if legacyExists {
            return start + "It is probably the old copy on your Desktop. In chrome://extensions remove Chrupio Companion, then load it again from \(folder)."
        }
        return start + "1. In chrome://extensions click the reload arrow on Chrupio Companion. "
            + "2. If this note is still here after 30 seconds, remove Chrupio Companion and load it again from \(folder)."
    }

    /// The extension connected on an earlier run, and now the browser runs without a word from it.
    public static func silentNote(folder: String) -> String {
        "Chrome is running, but the Chrupio extension has not connected. In chrome://extensions check that Chrupio Companion is there and turned on. If it is missing, load it again from \(folder)."
    }

    /// The extension gets its key through a helper Chrome starts from the app's own location, and Chrupio registers
    /// that helper only from the Applications folder.
    public static let notInApplicationsNote = "The Chrome extension can't connect to this copy of Chrupio. Move Chrupio to your Applications folder, open it from there, then reload Chrupio Companion in chrome://extensions."

    /// The app has no key of its own, so no extension can connect; reloading the extension would not help.
    public static func missingKeyNote(file: String) -> String {
        "Chrupio could not create its extension key (\(file)), so the Chrome extension can't connect. Check that the folder can be written to, then quit and reopen Chrupio."
    }

    public static func refusedCopyNotification(legacyExists: Bool) -> String {
        legacyExists ? "Chrome runs an old copy that Chrupio no longer accepts. Open Chrupio to remove it and load the new one."
            : "Chrome runs a copy that Chrupio does not accept. Open Chrupio to reload it."
    }

    public static let silentNotification = "Chrome is running, but the extension has not connected, so calls are recorded without titles or names. Open Chrupio to fix it."
}
