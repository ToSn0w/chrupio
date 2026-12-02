import CryptoKit
import Foundation

/// Writes finished meetings as Markdown files with YAML frontmatter, one file per meeting. Every save rewrites the
/// file; a version the user edited since Chrupio last wrote it is first kept as a copy next to it.
public struct MeetingExporter: Sendable {
    public let folder: URL
    /// Holds, per meeting, the hash of the note as Chrupio last wrote it, so an edit made in the notes folder can be
    /// told from Chrupio's own text. Next to the meetings folder: not in it (the folder watch would wake) and not
    /// in the notes folder, which is the user's.
    public let stateFolder: URL

    public static var defaultStateFolder: URL {
        MeetingStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("export-state", isDirectory: true)
    }

    /// In the home folder rather than ~/Documents, which macOS guards with a privacy prompt
    /// for both this app and the terminal that runs Claude Code.
    public static var defaultFolder: URL {
        UserHome.url.appendingPathComponent("Chrupio Notes", isDirectory: true)
    }

    /// The default folder however it is spelled (trailing slash, `..`); only this folder is made 0700.
    public static func isDefaultFolder(_ folder: URL) -> Bool {
        folder.standardizedFileURL.path == defaultFolder.standardizedFileURL.path
    }

    public init(folder: URL = MeetingExporter.defaultFolder, stateFolder: URL = MeetingExporter.defaultStateFolder) {
        self.folder = folder
        self.stateFolder = stateFolder
    }

    /// The exporter the app's settings describe, for processes other than the app (nil when export is off).
    public static func fromAppSettings(_ defaults: UserDefaults? = UserDefaults(suiteName: "com.chrupio.app")) -> MeetingExporter? {
        guard let defaults else { return MeetingExporter() }
        if defaults.object(forKey: "exportMarkdown") != nil, !defaults.bool(forKey: "exportMarkdown") { return nil }
        let path = defaults.string(forKey: "exportFolderPath") ?? defaultFolder.path
        return MeetingExporter(folder: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Meetings still being captured or transcribed have no stable content yet.
    public static func isExportable(_ meeting: Meeting) -> Bool {
        meeting.status != .recording && meeting.status != .transcribing
    }

    public static func fileName(for meeting: Meeting) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let forbidden = CharacterSet(charactersIn: "/:\\\n\r\t").union(.controlCharacters)
        var title = meeting.title.components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if title.hasPrefix(".") { title = String(title.drop { $0 == "." }) }
        if title.isEmpty { title = "Meeting" }
        if title.count > 80 { title = String(title.prefix(80)).trimmingCharacters(in: .whitespaces) }
        // APFS allows 255 UTF-8 bytes per name; 80 characters of CJK or emoji can exceed what is left.
        while title.utf8.count > maxTitleBytes { title.removeLast() }
        title = title.trimmingCharacters(in: .whitespaces)
        if title.isEmpty { title = "Meeting" }
        return "\(formatter.string(from: meeting.startedAt)) \(title) [\(shortID(meeting.id))].md"
    }

    /// Leaves room for the date, short id and extension within the 255-byte name limit.
    static let maxTitleBytes = 180

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    /// The end of every file name `fileName(for:)` builds for this meeting.
    static func fileSuffix(for id: UUID) -> String {
        " [\(shortID(id))].md"
    }

    /// Whether `name` is shaped like a note this app writes: `… [xxxxxxxx].md` with a lowercase hex short id.
    public static func isExportFileName(_ name: String) -> Bool {
        name.range(of: #" \[[0-9a-f]{8}\]\.md$"#, options: .regularExpression) != nil
    }

    /// Said in every exported file, so nobody keeps their own notes in it unawares.
    static let rewrittenNotice = "Chrupio rewrites this file whenever the meeting changes. A version edited here is kept as a copy named \"… (edited <date>).md\"."

    /// `exported` adds the line that says the file is rewritten; the MCP server shows the same frontmatter without it.
    public static func frontmatter(_ meeting: Meeting, exported: Bool = false) -> String {
        // Local offset (e.g. +07:00) so the times match the file name and the "When" line.
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        var lines = ["---"]
        lines.append("id: \(meeting.id.uuidString)")
        lines.append("title: \(yamlString(meeting.title))")
        lines.append("platform: \(meeting.platform.rawValue)")
        lines.append("started: \(iso.string(from: meeting.startedAt))")
        if let end = meeting.endedAt { lines.append("ended: \(iso.string(from: end))") }
        lines.append("duration_minutes: \(Int((meeting.duration / 60).rounded()))")
        lines.append("status: \(meeting.status.rawValue)")
        lines.append("attendees: [\(meeting.attendees.map(yamlString).joined(separator: ", "))]")
        // Their own key, so tools that read `attendees` keep getting confirmed people only.
        let heard = meeting.heardOnlyNames
        if !heard.isEmpty { lines.append("heard_only: [\(heard.map(yamlString).joined(separator: ", "))]") }
        if let url = meeting.url { lines.append("url: \(yamlString(url))") }
        lines.append("source: chrupio")
        if exported { lines.append("generated: \(yamlString(rewrittenNotice))") }
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    public static func document(_ meeting: Meeting) -> String {
        frontmatter(meeting, exported: true) + "\n\n" + TranscriptFormatter.markdown(meeting)
    }

    static func yamlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        return "\"\(escaped)\""
    }

    /// Writes the meeting's file and removes older files for the same meeting (e.g. after a rename). A file the user
    /// changed since Chrupio last wrote it is copied to "<name> (edited <date>).md" before it is overwritten or
    /// removed; when that copy can't be made the export fails and the file is left alone.
    @discardableResult
    public func export(_ meeting: Meeting, now: Date = Date()) throws -> URL? {
        guard Self.isExportable(meeting) else { return nil }
        // A folder Chrupio creates is private; a folder the user picked keeps its mode. Notes are always 0600.
        if !FileManager.default.fileExists(atPath: folder.path) { try FilePermissions.ensurePrivateDirectory(folder) }
        let url = folder.appendingPathComponent(Self.fileName(for: meeting))
        let data = Data(Self.document(meeting).utf8)
        let written = writtenHash(meeting.id)
        let existing = try? Data(contentsOf: url)
        if let existing, existing != data, Self.isEdited(existing, written: written) { try keepEdited(url, now: now) }
        if existing != data { try FilePermissions.writePrivately(data, to: url) }
        recordWritten(Self.hash(data), for: meeting.id)
        // Nothing is cleaned up unless the note just written can be told from the others.
        guard let current = Self.identity(url) else { return url }
        for stale in files(for: meeting.id) where stale.lastPathComponent != url.lastPathComponent {
            if Self.identity(stale) == current {
                // The same file: on a case-insensitive disk it keeps the old title's capitalization until renamed.
                // If that fails, the note is still there under the old spelling.
                _ = rename(stale.path, url.path)
                continue
            }
            // The file under the old title holds what Chrupio wrote before this export, unless the user edited it.
            if let old = try? Data(contentsOf: stale), Self.isEdited(old, written: written) {
                try? FileManager.default.moveItem(at: stale, to: editedCopy(of: stale, now: now))
            } else {
                try? FileManager.default.removeItem(at: stale)
            }
        }
        return url
    }

    /// The meeting was deleted: its note in this folder goes too, if it is exactly what Chrupio last wrote. An edited
    /// note, one that can't be read and one without a recorded hash stay. The hash always stays.
    public func remove(_ id: UUID) {
        guard let written = writtenHash(id) else { return }
        for file in files(for: id) {
            guard let data = try? Data(contentsOf: file), Self.hash(data) == written else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: The user's edits

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The file is not what Chrupio last wrote. Without a recorded hash (a note exported before hashes were kept)
    /// nothing can be told, and the file counts as Chrupio's own, as it always did.
    static func isEdited(_ data: Data, written: String?) -> Bool {
        guard let written else { return false }
        return hash(data) != written
    }

    func stateFile(for id: UUID) -> URL { stateFolder.appendingPathComponent("\(id.uuidString).sha256") }

    /// The hash of this meeting's note as Chrupio last wrote it; nil when none was recorded.
    func writtenHash(_ id: UUID) -> String? {
        (try? String(contentsOf: stateFile(for: id), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func recordWritten(_ hash: String, for id: UUID) {
        guard writtenHash(id) != hash else { return }
        try? FilePermissions.ensurePrivateDirectory(stateFolder)
        _ = try? FilePermissions.writePrivately(Data(hash.utf8), to: stateFile(for: id))
    }

    /// "<name> (edited 2026-11-30 1432).md" next to `file`, numbered when that minute already has one. The name no
    /// longer ends in the meeting's "[id].md", so Chrupio never rewrites or removes the copy.
    func editedCopy(of file: URL, now: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let name = file.deletingPathExtension().lastPathComponent + " (edited \(formatter.string(from: now)))"
        var copy = folder.appendingPathComponent(name + ".md")
        var number = 2
        while FileManager.default.fileExists(atPath: copy.path) {
            copy = folder.appendingPathComponent("\(name) \(number).md")
            number += 1
        }
        return copy
    }

    private func keepEdited(_ file: URL, now: Date) throws {
        try FileManager.default.copyItem(at: file, to: editedCopy(of: file, now: now))
    }

    /// Exports every exportable meeting; returns how many were written and the first error, if any.
    @discardableResult
    public func exportAll(_ meetings: [Meeting]) -> (written: Int, error: Error?) {
        var written = 0
        var firstError: Error?
        for meeting in meetings {
            do {
                if try export(meeting) != nil { written += 1 }
            } catch {
                firstError = firstError ?? error
            }
        }
        return (written, firstError)
    }

    /// Removes this app's files from a folder the user moved away from, so two folders don't drift apart. The
    /// recorded hashes stay: they now describe the notes in the new folder. A note that isn't what Chrupio last
    /// wrote (the user edited it there) is not deleted but renamed to its "(edited <date>)" copy.
    public static func removeExports(in folder: URL, ids: [UUID], stateFolder: URL = MeetingExporter.defaultStateFolder, now: Date = Date()) {
        let exporter = MeetingExporter(folder: folder, stateFolder: stateFolder)
        ids.forEach { exporter.removeFiles(for: $0, now: now) }
    }

    /// Clears this folder of the meeting's notes without touching the recorded hash; an edited note is kept as a copy.
    func removeFiles(for id: UUID, now: Date = Date()) {
        let written = writtenHash(id)
        for file in files(for: id) {
            // A file that can't be read is left where it is rather than deleted unseen.
            guard let data = try? Data(contentsOf: file) else { continue }
            if Self.isEdited(data, written: written) {
                try? FileManager.default.moveItem(at: file, to: editedCopy(of: file, now: now))
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func files(for id: UUID) -> [URL] {
        let suffix = Self.fileSuffix(for: id)
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.lastPathComponent.hasSuffix(suffix) }
    }

    /// Which file a path leads to, however its name is spelled; nil when it can't be read.
    private static func identity(_ url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
}
