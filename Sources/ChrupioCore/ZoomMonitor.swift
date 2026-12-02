import AppKit
import ApplicationServices
import Foundation
import os

/// One element of an Accessibility tree as the participant walk reads it: Zoom's own elements in the app, plain
/// values in tests. Every property costs a call into Zoom there, so the walk reads each once.
protocol AccessibilityNode {
    var role: String { get }
    var title: String { get }
    var label: String { get }
    var value: String? { get }
    var children: [Self] { get }
}

/// Reads Zoom's meeting window and participant list through the macOS Accessibility API.
public enum ZoomMonitor {
    /// An Accessibility element as plain values, for trees built in tests.
    struct Element: AccessibilityNode, Sendable, Equatable {
        var role: String
        var title = ""
        var label = ""
        var value: String?
        var children: [Element] = []
    }

    /// A live element of Zoom's windows.
    private struct LiveElement: AccessibilityNode {
        let element: AXUIElement
        var role: String { attribute(element, kAXRoleAttribute) ?? "" }
        var title: String { attribute(element, kAXTitleAttribute) ?? "" }
        var label: String { attribute(element, kAXDescriptionAttribute) ?? "" }
        var value: String? { attribute(element, kAXValueAttribute) }
        var children: [LiveElement] { (attribute(element, kAXChildrenAttribute) ?? []).map(LiveElement.init) }
    }

    public struct Snapshot: Sendable, Equatable {
        public var isRunning: Bool
        public var hasMeetingWindow: Bool
        public var title: String?
        public var participants: [String]
        public var selfName: String?
        /// Who Zoom marks as talking right now ("Talking: Anna Nowak", a tile labelled "Anna Nowak, talking").
        public var activeSpeakers: [String] = []
        /// Names on video tiles; the participant list is closed during most calls.
        public var tileNames: [String] = []
        /// Distinct labels in the meeting window, kept to tune the parsing from real calls.
        public var labels: [String] = []
        /// Titles of Zoom's windows; newer Zoom builds name the meeting window differently.
        public var windowTitles: [String] = []
        /// Every window of the Zoom process: the Accessibility windows with their roles, then the window server's
        /// list, which also has windows on other Spaces and the floating meeting controls. Logged in the probe.
        public var windows: [WindowInfo] = []
    }

    public struct WindowInfo: Sendable, Equatable {
        /// "ax" for an Accessibility window, "cg" for the window server's list.
        public var source: String
        public var title: String?
        public var role: String?
        public var subrole: String?
        /// Window server only: layer (0 for normal windows), whether it is on screen now, and its size.
        public var layer: Int?
        public var onScreen: Bool?
        public var size: String?

        public init(source: String, title: String?, role: String? = nil, subrole: String? = nil,
                    layer: Int? = nil, onScreen: Bool? = nil, size: String? = nil) {
            self.source = source
            self.title = title
            self.role = role
            self.subrole = subrole
            self.layer = layer
            self.onScreen = onScreen
            self.size = size
        }

        public var json: AnyJSON {
            var object: [String: AnyJSON] = ["source": .string(source)]
            if let title { object["title"] = .string(title) }
            if let role { object["role"] = .string(role) }
            if let subrole { object["subrole"] = .string(subrole) }
            if let layer { object["layer"] = .number(Double(layer)) }
            if let onScreen { object["onScreen"] = .bool(onScreen) }
            if let size { object["size"] = .string(size) }
            return .object(object)
        }
    }

    /// Which Accessibility windows the label walk reads. A window titled like a meeting wins. Otherwise, when exactly
    /// one window that isn't Zoom's home or settings window is a standard window, that is taken as the meeting window
    /// (the floating controls and dialogs have other subroles). Otherwise every window but home and settings, as before.
    public static func labelWindows(_ windows: [WindowInfo]) -> [Int] {
        let meeting = windows.indices.filter { windows[$0].title.map(isMeetingWindowTitle) ?? false }
        if !meeting.isEmpty { return meeting }
        let others = windows.indices.filter { !isHomeWindowTitle(windows[$0].title ?? "") }
        let standard = others.filter { windows[$0].subrole == kAXStandardWindowSubrole as String }
        return standard.count == 1 ? standard : others
    }

    /// The window server's entries for `pid`, including off-screen windows (other Spaces, minimized, hidden).
    /// Titles need Screen Recording permission; without it they are nil.
    public static func windowServerWindows(pid: pid_t) -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.filter { ($0[kCGWindowOwnerPID as String] as? Int).map { pid_t($0) == pid } ?? false }.map { entry in
            let bounds = entry[kCGWindowBounds as String] as? [String: Any]
            let size = bounds.flatMap { b -> String? in
                guard let width = b["Width"] as? Double, let height = b["Height"] as? Double else { return nil }
                return "\(Int(width))x\(Int(height))"
            }
            return WindowInfo(source: "cg", title: entry[kCGWindowName as String] as? String,
                              layer: entry[kCGWindowLayer as String] as? Int,
                              onScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false, size: size)
        }
    }

    public static let bundleID = "us.zoom.xos"

    private static let additionalNames = OSAllocatedUnfairLock(initialState: [String]())
    /// What the local user is called besides the macOS account's full name (the names set in the app's Settings);
    /// none by default. Zoom shows the name typed there, which is often not the account's. Used to find the local
    /// user's row in the participant list; set from any thread, read by the next scan.
    public static var additionalLocalNames: [String] {
        get { additionalNames.withLock { $0 } }
        set { additionalNames.withLock { $0 = newValue } }
    }

    /// Every name the local user's row may carry: the macOS account's full name, then the additional ones.
    static func localUserNames(account: String = NSFullUserName()) -> [String] {
        ([account] + additionalLocalNames).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    public static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    public static func promptForAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Elements one walk of the window tree may visit; a busy gallery view has thousands, and each costs an IPC call.
    public static let maxVisited = 500

    /// - Parameter includeLabels: walks the meeting window for talking indicators and tile names. Detection needs
    ///   only the window titles, so the walk runs only while a Zoom call is recorded.
    public static func snapshot(includeParticipants: Bool, includeLabels: Bool = true) -> Snapshot {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return Snapshot(isRunning: false, hasMeetingWindow: false, title: nil, participants: [], selfName: nil)
        }
        guard isAccessibilityTrusted else {
            return Snapshot(isRunning: true, hasMeetingWindow: false, title: nil, participants: [], selfName: nil)
        }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        // Child elements use the system-wide timeout (6 s by default), not the app element's.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        let windows: [AXUIElement] = attribute(element, kAXWindowsAttribute) ?? []
        let axWindows = windows.map { window in
            WindowInfo(source: "ax", title: attribute(window, kAXTitleAttribute), role: attribute(window, kAXRoleAttribute),
                       subrole: attribute(window, kAXSubroleAttribute))
        }
        let titles = axWindows.compactMap(\.title)
        let meetingTitle = titles.first(where: isMeetingWindowTitle)

        var participants: [String] = []
        var selfName: String?
        if includeParticipants {
            // A list known only by its shape is trusted in a call window; Zoom's home window lists contacts and chats.
            let callWindows = Set(labelWindows(axWindows))
            let roots = windows.enumerated().map { (root: LiveElement(element: $1), isCallWindow: callWindows.contains($0)) }
            (participants, selfName) = Self.participants(in: roots, localNames: localUserNames())
        }
        var snapshot = Snapshot(isRunning: true, hasMeetingWindow: meetingTitle != nil, title: meetingTitle,
                                participants: participants, selfName: selfName)
        snapshot.windowTitles = titles
        // The full list is for the probe, written with the participant scan.
        if includeParticipants { snapshot.windows = axWindows + windowServerWindows(pid: app.processIdentifier) }
        if includeLabels {
            var labels: [String] = []
            var labelsVisited = 0
            // Called only while Zoom holds the mic or shows a meeting; a call window with a title the list doesn't know
            // (a meeting topic, a new Zoom build) is still walked, only the home and settings windows are skipped.
            let meetingWindows = labelWindows(axWindows).map { windows[$0] }
            for window in meetingWindows {
                collectLabels(in: window, depth: 0, visited: &labelsVisited, labels: &labels)
            }
            var unique = Set<String>()
            labels = labels.filter { unique.insert($0).inserted }
            snapshot.labels = Array(labels.prefix(200))
            snapshot.activeSpeakers = labels.compactMap { Self.speakerName(fromLabel: $0) }
            snapshot.tileNames = labels.compactMap { Self.tileName(fromLabel: $0) }
        }
        return snapshot
    }

    /// The speaker a label marks as talking: "Talking: Anna Nowak", "Anna Nowak is talking", "Anna Nowak, Speaking".
    public static func speakerName(fromLabel label: String) -> String? {
        for regex in speakerPatterns {
            guard let match = regex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)),
                  let range = Range(match.range(at: 1), in: label) else { continue }
            let first = String(label[range]).components(separatedBy: ",").first!
            let name = parenthesized.stringByReplacingMatches(in: first, range: NSRange(first.startIndex..., in: first), withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.count >= 2, name.count <= 60, name.split(separator: " ").count <= 4, !Self.notNames.contains(where: {
                name.lowercased() == $0 || name.lowercased().hasPrefix($0 + " ")
            }) { return name }
        }
        return nil
    }

    // Built once: a scan parses up to a few hundred labels every couple of seconds.
    static let speakerPatterns: [NSRegularExpression] = [
        #"^(?:talking|speaking|active speaker|mówi)\s*:\s*(.+)$"#,
        // The keyword must end the label, or chat lines like "Stop talking about it" would name "Stop".
        #"^(.+?)(?:,\s*|\s+is\s+|\s+)(?:talking|speaking|mówi)(?:\s+now)?\s*\.?$"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    static let parenthesized = try! NSRegularExpression(pattern: #"\s*\([^)]*\)"#)
    static let openParenthesis = try! NSRegularExpression(pattern: #"\s*\([^)]*\)?"#)
    static let tileState = try! NSRegularExpression(pattern: #"\b(?:video|audio|camera|muted|unmuted|talking|speaking)\b"#,
                                                                        options: [.caseInsensitive])
    /// English only; other languages are covered by `selfRow`.
    static let meMarker = try! NSRegularExpression(pattern: #"\((?:[^)]*\b)?me\)"#, options: [.caseInsensitive])
    /// The bracket right after a row's name, before any comma: "(Host, me)", "(Gastgeber, ich)", "(3)".
    static let rowMarker = try! NSRegularExpression(pattern: #"^[^(,]*\(([^)]*)\)"#)

    /// A time of day, as chat rows carry it: "10:02", "9.41".
    static let clockTime = try! NSRegularExpression(pattern: #"\b\d{1,2}[:.]\d{2}\b"#)

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Openings of sentences that end in "talking"/"speaking" but aren't a person.
    static let notNames = ["not", "no one", "nobody", "someone", "everyone", "i", "you", "we", "they", "he", "she", "who", "stop", "start", "keep", "was", "were"]

    /// The person on a video tile: "Anna Nowak, Video on", "Anna Nowak (Host), computer audio unmuted".
    public static func tileName(fromLabel label: String) -> String? {
        let parts = label.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, parts.dropFirst().contains(where: { matches(tileState, $0) }) else { return nil }
        return parseParticipantRow(label)?.name
    }


    private static func collectLabels(in element: AXUIElement, depth: Int, visited: inout Int, labels: inout [String]) {
        visited += 1
        guard depth < 16, visited <= maxVisited else { return }
        for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let text: String = attribute(element, name) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 2, trimmed.count <= 120 { labels.append(trimmed) }
            }
        }
        let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
        for child in children {
            collectLabels(in: child, depth: depth + 1, visited: &visited, labels: &labels)
        }
    }

    /// Zoom windows that are never the call itself.
    public static func isHomeWindowTitle(_ title: String) -> Bool {
        let lower = title.lowercased()
        return lower.hasPrefix("zoom workplace") || lower == "settings"
    }

    public static func isMeetingWindowTitle(_ title: String) -> Bool {
        let lower = title.lowercased()
        return lower.hasPrefix("zoom meeting") || lower.hasPrefix("zoom webinar")
            || lower == "meeting" || lower.hasPrefix("participants")
    }

    /// Parses one participant row label, e.g. "Anna Nowak (Host, me), Computer audio muted, Video off".
    public static func parseParticipantRow(_ label: String) -> (name: String, isMe: Bool)? {
        parseRow(label).map { ($0.name, $0.isMe) }
    }

    /// One row of a participant list.
    struct Row: Equatable {
        var name: String
        /// The row carries the English "(me)" marker.
        var isMe: Bool
        /// What the bracket after the name holds, in Zoom's language: "Host, me", "Gastgeber, ich".
        var marker: String?
        /// Short phrases follow the name, as a participant's microphone and camera state does ("Video off").
        var hasState = false
        /// A time of day or a sentence follows the name: a chat message, not a participant.
        var isMessage = false
    }

    /// Row and button titles of the English panel that aren't people; other languages rely on the checks in `parseRow`.
    static let englishJunk = ["participants", "invite", "mute all", "more", "search", "chat", "waiting room", "in the meeting"]
    /// Role words Zoom puts in the bracket in English; a bracket with only these doesn't mark the local user.
    static let englishRoles: Set<String> = ["host", "co-host", "guest", "external", "unverified", "panelist", "attendee", "interpreter"]

    /// The person a row label names; nil for rows that aren't a person in any language: section headers with a
    /// count ("Waiting Room (1)", "Teilnehmer (3)"), labels without letters, and sentences too long for a name.
    static func parseRow(_ label: String) -> Row? {
        let first = label.components(separatedBy: ",").first ?? label
        let name = openParenthesis.stringByReplacingMatches(in: first, range: NSRange(first.startIndex..., in: first), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = rowMarker.firstMatch(in: label, range: NSRange(label.startIndex..., in: label))
            .flatMap { Range($0.range(at: 1), in: label) }.map { label[$0].trimmingCharacters(in: .whitespaces) }
        // A bracket holding only a number counts the rows of a section.
        if let marker, !marker.isEmpty, marker.allSatisfy(\.isNumber) { return nil }
        guard name.count >= 2, name.count <= 60, name.contains(where: \.isLetter), name.split(separator: " ").count <= 5,
              !englishJunk.contains(where: { name.lowercased().hasPrefix($0) }) else { return nil }
        // What follows the name and its bracket, piece by piece.
        let afterName = rowMarker.firstMatch(in: label, range: NSRange(label.startIndex..., in: label))
            .flatMap { Range($0.range, in: label) }.map { String(label[$0.upperBound...]) }
            ?? label.components(separatedBy: ",").dropFirst().joined(separator: ",")
        let details = afterName.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let isMessage = details.contains { detail in
            matches(clockTime, detail) || detail.count > 40 || detail.split(separator: " ").count > 5
                || [".", "!", "?"].contains(detail.suffix(1))
        }
        return Row(name: name, isMe: matches(meMarker, label), marker: marker?.isEmpty == false ? marker : nil,
                   hasState: !details.isEmpty && !isMessage, isMessage: isMessage)
    }

    /// A row that heads a section of the list and counts its rows: "Waiting Room (1)", "Teilnehmer (3)".
    static func isSectionHeader(_ label: String) -> Bool {
        guard let match = rowMarker.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)),
              let range = Range(match.range(at: 1), in: label) else { return false }
        let count = label[range].trimmingCharacters(in: .whitespaces)
        return !count.isEmpty && count.allSatisfy(\.isNumber)
    }

    /// The local user's row in the English panel: the row marked "(me)", else the row with the local user's name,
    /// else the first row when its bracket holds more than an English role.
    static func selfRow(in rows: [Row], localNames: [String]) -> Row? {
        if let marked = rows.first(where: \.isMe) { return marked }
        let local = Set(localNames.map(PersonName.key).filter { !$0.isEmpty })
        if let named = rows.first(where: { local.contains(PersonName.key($0.name)) }) { return named }
        guard let first = rows.first, let marker = first.marker else { return nil }
        return marksLocalUser(marker) ? first : nil
    }

    /// The bracket holds a word that is not an English role, so it may be the local user's marker in Zoom's language.
    private static func marksLocalUser(_ marker: String) -> Bool {
        let words = marker.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return words.contains { !englishRoles.contains($0) }
    }

    /// Whether a list known only by its shape reads like a participant list: every person once, no chat messages,
    /// and rows that carry a bracket (a role, the local user's marker) or microphone and camera state. A chat list
    /// repeats its senders and carries times or sentences; a list of plain labels (settings tabs) carries nothing.
    static func looksLikeParticipantList(_ rows: [Row]) -> Bool {
        guard !rows.contains(where: \.isMessage), rows.contains(where: { $0.marker != nil || $0.hasState }) else { return false }
        return Set(rows.map { PersonName.key($0.name) }).count == rows.count
    }

    /// The local user's row in a list known only by its shape. Zoom lists the local user first, so only the first
    /// row of the list or of one of its sections is looked at: a row with the local user's name or the English
    /// marker, or one whose bracket holds more than an English role and that carries microphone or camera state
    /// (a guest in the waiting room has a bracket at most). A matching name further down is somebody else's list.
    /// - Parameter sectionStarts: indices of the rows that open the list or follow a section header.
    static func selfRowByShape(in rows: [Row], sectionStarts: [Int], localNames: [String]) -> Row? {
        let local = Set(localNames.map(PersonName.key).filter { !$0.isEmpty })
        for index in sectionStarts where rows.indices.contains(index) {
            let row = rows[index]
            if row.isMe || local.contains(PersonName.key(row.name)) { return row }
            if let marker = row.marker, row.hasState, marksLocalUser(marker) { return row }
        }
        return nil
    }

    /// Roles of the containers Zoom has used for the participant list.
    static let listRoles: Set<String> = [kAXOutlineRole as String, kAXTableRole as String, kAXListRole as String]

    /// The row labels of one list, top to bottom.
    struct RowGroup: Equatable {
        /// The list, or something around it, is titled "Participants": the English panel.
        var titled: Bool
        var labels: [String] = []
    }

    /// The participant names in Zoom's windows and which of them is the local user. A list titled "Participants"
    /// (English) is taken as it is. In any other language the list is known by its shape: an outline, table or list
    /// in a call window that reads like a participant list (`looksLikeParticipantList`) and has the local user's
    /// row first (`selfRowByShape`); the longest such list wins. When none qualifies no names are returned: a chat
    /// or waiting-room list taken for the attendees would name the wrong people, and a guest as the local user.
    /// - Parameter localNames: what the local user may be called (the macOS account's full name, the names in Settings).
    static func participants<Node: AccessibilityNode>(in windows: [(root: Node, isCallWindow: Bool)],
                                                      localNames: [String]) -> (names: [String], selfName: String?) {
        var groups: [RowGroup] = []
        var visited = 0
        for window in windows {
            collectRowGroups(in: window.root, depth: 0, visited: &visited, titled: false, byShape: window.isCallWindow,
                             group: nil, groups: &groups)
        }
        let lists = groups.map { group -> (titled: Bool, rows: [Row], sectionStarts: [Int]) in
            var rows: [Row] = []
            var sectionStarts: [Int] = []
            var opensSection = true
            for label in group.labels {
                if let row = parseRow(label) {
                    if opensSection { sectionStarts.append(rows.count) }
                    opensSection = false
                    rows.append(row)
                } else if isSectionHeader(label) {
                    opensSection = true
                }
            }
            return (group.titled, rows, sectionStarts)
        }.filter { !$0.rows.isEmpty }
        var seen = Set<String>()
        let titled = lists.filter(\.titled).map(\.rows)
        if !titled.isEmpty {
            let names = titled.joined().map(\.name).filter { seen.insert($0.lowercased()).inserted }
            return (names, titled.lazy.compactMap { selfRow(in: $0, localNames: localNames) }.first?.name)
        }
        var best: (rows: [Row], selfName: String)?
        for list in lists where list.rows.count > (best?.rows.count ?? 0) && looksLikeParticipantList(list.rows) {
            guard let me = selfRowByShape(in: list.rows, sectionStarts: list.sectionStarts, localNames: localNames) else { continue }
            best = (list.rows, me.name)
        }
        guard let best else { return ([], nil) }
        return (best.rows.map(\.name).filter { seen.insert($0.lowercased()).inserted }, best.selfName)
    }

    /// Gathers the rows of every list under `node`, each list as its own group; rows belong to the innermost list.
    /// - Parameter byShape: lists without the English title are gathered too.
    private static func collectRowGroups<Node: AccessibilityNode>(in node: Node, depth: Int, visited: inout Int, titled: Bool,
                                                                  byShape: Bool, group: Int?, groups: inout [RowGroup]) {
        visited += 1
        guard depth < 14, visited <= maxVisited else { return }
        let role = node.role
        let title = node.title
        let label = node.label
        let isTitled = titled || title.lowercased().hasPrefix("participants") || label.lowercased().hasPrefix("participants")
        if let group, role == kAXRowRole as String || role == kAXCellRole as String {
            // A row holding only a button or a search field has no text of its own and is skipped.
            let text = !label.isEmpty ? label : title.isEmpty ? firstStaticText(in: node) ?? "" : title
            if !text.isEmpty { groups[group].labels.append(text) }
            return
        }
        var group = group
        let isList = listRoles.contains(role)
        if (isList && (isTitled || byShape)) || (group == nil && isTitled) {
            groups.append(RowGroup(titled: isTitled))
            group = groups.count - 1
        }
        for child in node.children {
            collectRowGroups(in: child, depth: depth + 1, visited: &visited, titled: isTitled, byShape: byShape,
                             group: group, groups: &groups)
        }
    }

    private static func firstStaticText<Node: AccessibilityNode>(in node: Node, depth: Int = 0) -> String? {
        guard depth < 4 else { return nil }
        if node.role == kAXStaticTextRole as String, let value = node.value, !value.isEmpty { return value }
        for child in node.children {
            if let text = firstStaticText(in: child, depth: depth + 1) { return text }
        }
        return nil
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
