import Foundation
@testable import ChrupioCore
import XCTest

private func sampleMeeting(
    title: String = "Pricing review",
    startedAt: Date = Date(timeIntervalSince1970: 1_790_000_000),
    status: MeetingStatus = .done,
    summary: String? = "## Overview\nAgreed on the new price.\n\n## Action items\n- [ ] Sam: send the contract (Monday)\n- [ ] You: update the deck"
) -> Meeting {
    Meeting(
        title: title, platform: .meet, startedAt: startedAt, endedAt: startedAt + 1_800,
        attendees: ["Sam Lee", "Anna"], selfName: "Lukasz", url: "https://meet.google.com/abc-defg-hij",
        segments: [
            TranscriptSegment(start: 0, end: 4, speaker: .me, text: "Can we talk about pricing?"),
            TranscriptSegment(start: 5, end: 9, speaker: .remote("Sam Lee"), text: "Yes, the contract goes out Monday."),
        ],
        summary: summary.map { MeetingSummary(markdown: $0, model: "llama3.2:3b") },
        status: status
    )
}

final class MeetingExporterTests: XCTestCase {
    var folder: URL!
    var state: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID())")
        state = FileManager.default.temporaryDirectory.appendingPathComponent("export-state-\(UUID())")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: state)
    }

    private func notes() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func testAnEditedNoteIsCopiedBeforeItIsOverwritten() throws {
        let exporter = MeetingExporter(folder: folder, stateFolder: state)
        var meeting = sampleMeeting()
        let url = try XCTUnwrap(exporter.export(meeting))
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("\ngenerated: \"Chrupio rewrites this file"), "the file says it is rewritten")
        XCTAssertFalse(MeetingExporter.frontmatter(meeting).contains("generated:"), "only the exported file carries the line")
        XCTAssertTrue(notes().allSatisfy { !$0.hasSuffix(".sha256") }, "the hash is not kept in the notes folder")

        // Chrupio's own text is overwritten without a copy, however often.
        meeting.typedNotes = "first"
        try exporter.export(meeting)
        try exporter.export(meeting)
        XCTAssertEqual(notes(), [url.lastPathComponent])

        // The user's version is kept next to the new one.
        let edited = try String(contentsOf: url, encoding: .utf8) + "\nMy own line."
        try edited.write(to: url, atomically: true, encoding: .utf8)
        meeting.typedNotes = "second"
        let when = Date(timeIntervalSince1970: 1_790_000_000)
        try exporter.export(meeting, now: when)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let copy = url.deletingPathExtension().lastPathComponent + " (edited \(formatter.string(from: when))).md"
        XCTAssertEqual(notes(), [copy, url.lastPathComponent].sorted())
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(copy), encoding: .utf8), edited)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("My own line."))
        XCTAssertFalse(MeetingExporter.isExportFileName(copy), "the copy is the user's: never rewritten or removed")

        // The copy is made once; the next save finds Chrupio's own text again.
        meeting.typedNotes = "third"
        try exporter.export(meeting, now: when)
        XCTAssertEqual(notes().count, 2)
        // A second edit in the same minute gets its own copy.
        try "mine again".write(to: url, atomically: true, encoding: .utf8)
        meeting.typedNotes = "fourth"
        try exporter.export(meeting, now: when)
        XCTAssertTrue(notes().contains(url.deletingPathExtension().lastPathComponent + " (edited \(formatter.string(from: when))) 2.md"))
    }

    func testARenameKeepsAnEditedNoteAsACopy() throws {
        let exporter = MeetingExporter(folder: folder, stateFolder: state)
        var meeting = sampleMeeting()
        let first = try XCTUnwrap(exporter.export(meeting))
        try "my rewrite".write(to: first, atomically: true, encoding: .utf8)
        meeting.title = "Renamed"
        let second = try XCTUnwrap(exporter.export(meeting))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        let copies = notes().filter { $0.contains("(edited ") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies[0].hasPrefix(first.deletingPathExtension().lastPathComponent))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(copies[0]), encoding: .utf8), "my rewrite")
        XCTAssertEqual(notes().count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testANoteExportedBeforeHashesWereKeptIsOverwrittenAsBefore() throws {
        let meeting = sampleMeeting()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(MeetingExporter.fileName(for: meeting))
        try "an older export".write(to: url, atomically: true, encoding: .utf8)
        try MeetingExporter(folder: folder, stateFolder: state).export(meeting)
        XCTAssertEqual(notes(), [url.lastPathComponent], "nothing says the old file was edited, so no copy is made")
    }

    func testExportWritesFrontmatterAndBody() throws {
        let meeting = sampleMeeting(title: "Q3: plan / \"draft\"")
        let url = try XCTUnwrap(MeetingExporter(folder: folder, stateFolder: state).export(meeting))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700,
                       "a folder Chrupio creates is private")
        XCTAssertFalse(url.lastPathComponent.contains("/"))
        XCTAssertFalse(url.lastPathComponent.contains(":"))
        XCTAssertTrue(url.lastPathComponent.hasSuffix(" [\(meeting.id.uuidString.prefix(8).lowercased())].md"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("---\nid: \(meeting.id.uuidString)\n"))
        XCTAssertTrue(text.contains(#"title: "Q3: plan / \"draft\"""#))
        XCTAssertTrue(text.contains(#"attendees: ["Sam Lee", "Anna"]"#))
        XCTAssertTrue(text.contains("duration_minutes: 30"))
        XCTAssertTrue(text.contains("- [ ] Sam: send the contract (Monday)"))
        XCTAssertTrue(text.contains("**Sam Lee** [00:05]: Yes, the contract goes out Monday."))
    }

    func testRenameReplacesOldFileAndRemoveDeletesIt() throws {
        let exporter = MeetingExporter(folder: folder, stateFolder: state)
        var meeting = sampleMeeting()
        let first = try XCTUnwrap(exporter.export(meeting))
        meeting.title = "Renamed"
        let second = try XCTUnwrap(exporter.export(meeting))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        exporter.remove(meeting.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testSkipsLiveMeetings() throws {
        let exporter = MeetingExporter(folder: folder, stateFolder: state)
        XCTAssertNil(try exporter.export(sampleMeeting(status: .recording)))
        XCTAssertNil(try exporter.export(sampleMeeting(status: .transcribing)))
        XCTAssertEqual(exporter.exportAll([sampleMeeting(), sampleMeeting(status: .recording)]).written, 1)
    }

    func testLeavingAFolderKeepsTheHashesAndTheUsersEdits() throws {
        let old = MeetingExporter(folder: folder, stateFolder: state)
        let untouched = sampleMeeting(), edited = sampleMeeting()
        let plain = try XCTUnwrap(old.export(untouched))
        let changed = try XCTUnwrap(old.export(edited))
        try "my own notes".write(to: changed, atomically: true, encoding: .utf8)
        try "not Chrupio's".write(to: folder.appendingPathComponent("todo.md"), atomically: true, encoding: .utf8)

        // The notes folder changes: everything is written to the new one, then the old one is cleared.
        let newFolder = FileManager.default.temporaryDirectory.appendingPathComponent("export-new-\(UUID())")
        defer { try? FileManager.default.removeItem(at: newFolder) }
        let new = MeetingExporter(folder: newFolder, stateFolder: state)
        XCTAssertNil(new.exportAll([untouched, edited]).error)
        let when = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T14:32:00Z"))
        MeetingExporter.removeExports(in: folder, ids: [untouched.id, edited.id], stateFolder: state, now: when)

        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.path), "a note nobody edited is removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: changed.path))
        let left = notes()
        XCTAssertEqual(left.count, 2, "\(left)")
        let copy = try XCTUnwrap(left.first { $0.contains("(edited ") })
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(copy), encoding: .utf8), "my own notes", "the edited note is kept as a copy, not deleted")
        XCTAssertFalse(MeetingExporter.isExportFileName(copy))
        XCTAssertTrue(left.contains("todo.md"))

        // The hashes written for the new folder are still there, so an edit made there is still noticed.
        for meeting in [untouched, edited] { XCTAssertNotNil(new.writtenHash(meeting.id)) }
        let moved = newFolder.appendingPathComponent(MeetingExporter.fileName(for: edited))
        try "edited in the new folder".write(to: moved, atomically: true, encoding: .utf8)
        var renamed = edited
        renamed.summary = MeetingSummary(markdown: "## Summary\nNew.", model: "claude")
        try new.export(renamed, now: when)
        let kept = try FileManager.default.contentsOfDirectory(atPath: newFolder.path).filter { $0.contains("(edited ") }
        XCTAssertEqual(kept.count, 1, "edit protection works in the new folder")

        // Deleting a meeting removes its unedited note but keeps its hash.
        let note = newFolder.appendingPathComponent(MeetingExporter.fileName(for: untouched))
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.path))
        new.remove(untouched.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.path))
        XCTAssertNotNil(new.writtenHash(untouched.id))
    }

    func testRemoveDeletesOnlyAnUneditedNoteAndKeepsTheHash() throws {
        let exporter = MeetingExporter(folder: folder, stateFolder: state)
        let untouched = sampleMeeting(), edited = sampleMeeting(), unknown = sampleMeeting(), unreadable = sampleMeeting()
        let plain = try XCTUnwrap(exporter.export(untouched))
        let changed = try XCTUnwrap(exporter.export(edited))
        let unclear = try XCTUnwrap(exporter.export(unknown))
        let locked = try XCTUnwrap(exporter.export(unreadable))
        try "my own notes".write(to: changed, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: exporter.stateFile(for: unknown.id))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        for meeting in [untouched, edited, unknown, unreadable] { exporter.remove(meeting.id) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.path))
        for file in [changed, unclear, locked] { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        XCTAssertEqual(try String(contentsOf: changed, encoding: .utf8), "my own notes")
        for meeting in [untouched, edited] { XCTAssertNotNil(exporter.writtenHash(meeting.id)) }
    }

    /// Skips the test on a case-sensitive disk, where the two spellings are two files.
    private func requireCaseInsensitiveDisk() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let probe = folder.appendingPathComponent("probe")
        try Data().write(to: probe)
        defer { try? FileManager.default.removeItem(at: probe) }
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.appendingPathComponent("PROBE").path),
                          "needs a case-insensitive disk")
    }

    func testACaseOnlyRenameKeepsOneNoteUnderTheNewName() throws {
        try requireCaseInsensitiveDisk()
        for hasHash in [true, false] {
            let exporter = MeetingExporter(folder: folder, stateFolder: state)
            var meeting = sampleMeeting(title: "standup")
            let first = try XCTUnwrap(exporter.export(meeting))
            // Notes exported before hashes were kept have none.
            if !hasHash { try FileManager.default.removeItem(at: exporter.stateFile(for: meeting.id)) }
            meeting.title = "Standup"
            let second = try XCTUnwrap(exporter.export(meeting))
            XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent)
            XCTAssertEqual(notes(), [second.lastPathComponent], "saved hash: \(hasHash)")
            XCTAssertEqual(try? String(contentsOf: second, encoding: .utf8), MeetingExporter.document(meeting))
            // The next save finds Chrupio's own note and makes no copy.
            meeting.typedNotes = "more"
            try exporter.export(meeting)
            XCTAssertEqual(notes(), [second.lastPathComponent], "saved hash: \(hasHash)")
            exporter.remove(meeting.id)
            XCTAssertEqual(notes(), [])
        }
    }

    func testACaseOnlyRenameCopiesAnEditedNoteOnce() throws {
        try requireCaseInsensitiveDisk()
        let exporter = MeetingExporter(folder: folder, stateFolder: state)
        var meeting = sampleMeeting(title: "standup")
        let first = try XCTUnwrap(exporter.export(meeting))
        try "my rewrite".write(to: first, atomically: true, encoding: .utf8)
        meeting.title = "Standup"
        let second = try XCTUnwrap(exporter.export(meeting))
        let copies = notes().filter { $0.contains("(edited ") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try copies.first.map { try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }, "my rewrite")
        XCTAssertEqual(notes().filter { !$0.contains("(edited ") }, [second.lastPathComponent])
        XCTAssertEqual(try? String(contentsOf: second, encoding: .utf8), MeetingExporter.document(meeting))
    }

    func testTestsNeverUseTheRealStateFolder() {
        XCTAssertNotEqual(MeetingExporter(folder: folder, stateFolder: state).stateFolder.standardizedFileURL.path,
                          MeetingExporter.defaultStateFolder.standardizedFileURL.path)
    }
}

final class MCPServerTests: XCTestCase {
    var root: URL!
    var server: MCPServer!
    var older: Meeting!
    var newer: Meeting!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID())")
        let store = MeetingStore(root: root)
        older = sampleMeeting(title: "Pricing review")
        newer = sampleMeeting(title: "Hiring sync", startedAt: older.startedAt + 86_400 * 3, summary: nil)
        try store.save(older)
        try store.save(newer)
        try store.save(sampleMeeting(title: "Live call", startedAt: older.startedAt + 86_400 * 9, status: .recording))
        // Never reach a running app from tests: edits go straight to the temporary store.
        server = MCPServer(store: store) { id, edit in try store.edit(id, edit).message }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func send(_ request: [String: Any]) throws -> [String: Any] {
        var message = request
        message["jsonrpc"] = "2.0"
        let line = String(data: try JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
        let response = try XCTUnwrap(server.handle(line: line))
        XCTAssertFalse(response.contains("\n"), "stdio messages must be one line")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    func callTool(_ name: String, _ arguments: [String: Any] = [:]) throws -> (text: String, isError: Bool) {
        let response = try send(["id": 9, "method": "tools/call", "params": ["name": name, "arguments": arguments]])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return (content[0]["text"] as? String ?? "", result["isError"] as? Bool ?? false)
    }

    func testInitializeNegotiatesVersion() throws {
        let response = try send(["id": 1, "method": "initialize", "params": ["protocolVersion": "2025-03-26"]])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        let unknown = try send(["id": 2, "method": "initialize", "params": ["protocolVersion": "1999-01-01"]])
        XCTAssertEqual((unknown["result"] as? [String: Any])?["protocolVersion"] as? String, MCPServer.supportedProtocolVersions[0])
    }

    func testNotificationsGetNoResponseAndErrorsAreReported() throws {
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNil(server.handle(line: "  "))
        XCTAssertTrue(server.handle(line: "{nope")!.contains("-32700"))
        let missing = try send(["id": 3, "method": "sampling/createMessage"])
        XCTAssertEqual((missing["error"] as? [String: Any])?["code"] as? Int, -32601)
        XCTAssertEqual(try send(["id": "abc", "method": "ping"])["id"] as? String, "abc")
    }

    func testToolsListMarksReadOnlyAndWriteTools() throws {
        let tools = try XCTUnwrap((try send(["id": 1, "method": "tools/list"])["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let readOnly = Set(["list_meetings", "search_meetings", "semantic_search", "get_meeting", "list_action_items"])
        let writes = Set(["set_action_item_done", "add_meeting_note", "rename_meeting", "update_summary", "assign_speaker"])
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), readOnly.union(writes))
        for tool in tools {
            let name = tool["name"] as? String ?? ""
            let annotations = tool["annotations"] as? [String: Any]
            XCTAssertEqual(annotations?["readOnlyHint"] as? Bool, readOnly.contains(name), name)
            XCTAssertEqual(annotations?["destructiveHint"] as? Bool ?? false, name == "update_summary", name)
        }
    }

    func testListMeetingsShowsLiveAndFilters() throws {
        let all = try callTool("list_meetings").text
        XCTAssertTrue(all.hasPrefix("3 meeting(s)"), all)
        XCTAssertTrue(all.contains("Live call"))
        XCTAssertTrue(all.contains("LIVE, recording now"))
        XCTAssertLessThan(all.range(of: "Hiring sync")!.lowerBound, all.range(of: "Pricing review")!.lowerBound)
        let since = MCPServer.day(newer.startedAt)
        XCTAssertFalse(try callTool("list_meetings", ["since": since]).text.contains("Pricing review"))
        XCTAssertTrue(try callTool("list_meetings", ["platform": "zoom"]).text.contains("No meetings"))
        XCTAssertTrue(try callTool("list_meetings", ["since": "yesterday"]).isError)
    }

    func testSearchMatchesTranscriptWithSnippet() throws {
        let result = try callTool("search_meetings", ["query": "NEW price"]).text
        XCTAssertTrue(result.contains("Pricing review"))
        XCTAssertTrue(result.contains("> "))
        XCTAssertFalse(result.contains("Hiring sync"))
        XCTAssertTrue(try callTool("search_meetings", ["query": "zebra"]).text.hasPrefix("No meetings"))
        XCTAssertTrue(try callTool("search_meetings").isError)
    }

    func testGetMeetingByIdPrefixAndLatest() throws {
        // Default: metadata, attendees, summary and action items, no transcript.
        let short = try callTool("get_meeting", ["id": older.id.uuidString.prefix(8).lowercased()]).text
        XCTAssertTrue(short.contains("# Pricing review"))
        XCTAssertFalse(short.contains("**Sam Lee** [00:05]"))
        XCTAssertTrue(short.contains("Sam: send the contract"))
        XCTAssertTrue(short.contains("transcript lines not shown; call get_meeting again with transcript true"))
        XCTAssertTrue(short.contains(older.id.uuidString), "front matter carries the id")
        for args: [String: Any] in [["transcript": true], ["include_transcript": true], ["transcript_offset": 0]] {
            let full = try callTool("get_meeting", args.merging(["id": older.id.uuidString]) { a, _ in a }).text
            XCTAssertTrue(full.contains("**Sam Lee** [00:05]"), "\(args)")
            XCTAssertTrue(full.contains("Sam: send the contract"))
        }
        XCTAssertFalse(try callTool("get_meeting", ["id": older.id.uuidString, "transcript": false, "transcript_offset": 0]).text
            .contains("**Sam Lee** [00:05]"))
        let latest = try callTool("get_meeting", ["id": "latest"]).text
        XCTAssertTrue(latest.contains("# Live call"))
        XCTAssertTrue(latest.contains("LIVE: this meeting is being recorded now"))
        let hiring = try callTool("get_meeting", ["id": newer.id.uuidString]).text
        XCTAssertTrue(hiring.contains("No summary yet"))
        XCTAssertTrue(try callTool("get_meeting", ["id": UUID().uuidString]).isError)
    }

    func testActionItems() throws {
        XCTAssertEqual(MCPServer.actionItems(in: "x\n- [ ] A: one\n  * [x] B: two\n- [ ] \n- plain"), ["A: one", "B: two"])
        let all = try callTool("list_action_items").text
        XCTAssertTrue(all.contains("[ ] Sam: send the contract (Monday)"), all)
        XCTAssertTrue(all.contains(older.id.uuidString))
        let mine = try callTool("list_action_items", ["owner": "you"]).text
        XCTAssertTrue(mine.contains("You: update the deck"))
        XCTAssertFalse(mine.contains("Sam:"))
    }

    func testUnknownToolIsProtocolError() throws {
        let response = try send(["id": 1, "method": "tools/call", "params": ["name": "delete_meeting"]])
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32602)
    }
}
