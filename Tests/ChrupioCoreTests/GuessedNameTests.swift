import Foundation
@testable import ChrupioCore
import XCTest

/// Names the summary only heard in speech: marked as guesses, renamed when the voice is named, listed as heard only.
final class GuessedNameTests: XCTestCase {
    /// Two minutes of a huddle: one voice the call page named, two it did not, and names said aloud.
    private func huddle(language: String? = "en", attendees: [String] = ["Anna Kowalska"]) -> Meeting {
        let lines: [(Speaker, String)] = [
            (.me, "Hi all, Mateusz, you start."),
            (.remote("Speaker 9"), "Thanks. I will send the report to Jarek on Friday."),
            (.remote("Anna Kowalska"), "I will review the budget."),
            (.remote("Speaker 2"), "Milena here, I will book the room."),
        ]
        let segments = lines.enumerated().map { index, line in
            TranscriptSegment(start: Double(index) * 30, end: Double(index) * 30 + 25, speaker: line.0, text: line.1)
        }
        return Meeting(title: "Huddle", platform: .slack, attendees: attendees, selfName: "Paweł Nowak", segments: segments,
                       status: .done, language: language)
    }

    private func notes() -> ClaudeNotes {
        ClaudeNotes(tldr: "Plans.",
                    people: [.init(name: "Mateusz", status: ["Sends the report"], speaker: "Speaker 9"),
                             .init(name: "Anna Kowalska", status: ["Reviews the budget"])],
                    decisions: [],
                    actionItems: [.init(owner: "Mateusz", task: "Send the report", ownerSpeaker: "Speaker 9"),
                                  .init(owner: "Anna Kowalska", task: "Review the budget")])
    }

    // MARK: Rendering

    func testAGuessedNameReadsAsAGuessInHeadingsAndOwners() {
        let markdown = notes().markdown(language: "en")
        XCTAssertTrue(markdown.contains("### Speaker 9 (probably Mateusz)\n"), markdown)
        XCTAssertTrue(markdown.contains("- [ ] Speaker 9 (probably Mateusz): Send the report"), markdown)
        XCTAssertFalse(markdown.contains("Mateusz (Speaker 9)"))
        // A voice the call page or a voice print named is no guess.
        XCTAssertTrue(markdown.contains("### Anna Kowalska\n"))
        XCTAssertTrue(markdown.contains("- [ ] Anna Kowalska: Review the budget"))
    }

    func testPolishUsesItsOwnWord() {
        let markdown = notes().markdown(language: "pl")
        XCTAssertTrue(markdown.contains("### Speaker 9 (prawdopodobnie Mateusz)"), markdown)
        XCTAssertTrue(markdown.contains("- [ ] Speaker 9 (prawdopodobnie Mateusz): Send the report"), markdown)
    }

    func testOtherLanguagesTakeTheWordFromTheModelsHeadingsOrFallBackToEnglish() {
        var german = notes()
        german.headings = ["probably": "vermutlich"]
        XCTAssertTrue(german.markdown(language: "de").contains("### Speaker 9 (vermutlich Mateusz)"))
        // Brackets, a colon or Markdown in the word would break the owner of a task line.
        for bad in ["wohl (evtl.)", "wohl: ja", "**wohl**|x", String(repeating: "w", count: 41), ""] {
            german.headings = ["probably": bad]
            XCTAssertTrue(german.markdown(language: "de").contains("### Speaker 9 (probably Mateusz)"), bad)
        }
        german.headings = nil
        XCTAssertTrue(german.markdown(language: "de").contains("- [ ] Speaker 9 (probably Mateusz): Send the report"))
        // Built-in languages never take the model's word.
        german.headings = ["probably": "vermutlich"]
        XCTAssertTrue(german.markdown(language: "pl").contains("(prawdopodobnie Mateusz)"))
        XCTAssertTrue(SummaryHeadings.translationRule(language: "de")?.contains("\"probably\"") == true)
        XCTAssertTrue(ClaudeNotes.schemaJSON.contains("\"probably\""))
    }

    func testTheOldFormWrittenByTheModelIsTurnedIntoTheMarkedOne() {
        let old = ClaudeNotes(tldr: "Plans.", people: [.init(name: "Jarek (Speaker 2)", status: ["Reported"])], decisions: [],
                              actionItems: [.init(owner: "Milena Sewerniak (Speaker 4)", task: "Book the room")])
        let markdown = old.markdown(language: "en")
        XCTAssertTrue(markdown.contains("### Speaker 2 (probably Jarek)"), markdown)
        XCTAssertTrue(markdown.contains("- [ ] Speaker 4 (probably Milena Sewerniak): Book the room"), markdown)
    }

    func testThePromptAsksForTheNameAndTheLabelApart() {
        XCTAssertFalse(ClaudePrompts.system.contains("written \"Name (Speaker 2)\""))
        XCTAssertTrue(ClaudePrompts.system.contains("\"owner_speaker\""))
        XCTAssertTrue(ClaudeNotes.schemaJSON.contains("\"owner_speaker\""))
        XCTAssertTrue(ClaudeNotes.schemaJSON.contains("\"speaker\""))
        XCTAssertTrue(ClaudeNotes.schemaJSON.contains("\"present\""))
    }

    func testAReplyWithTheNewFieldsDecodes() throws {
        let json = #"{"tldr":"x","people":[{"name":"Mateusz","speaker":"speaker 9","status":["a"],"blockers":[],"next_steps":[]}],"decisions":[],"action_items":[{"action":"Send it","owner":"Mateusz","owner_speaker":"Speaker 9","source_quote":"q","confidence":0.9,"tickets":[]}],"present":["Mateusz","Milena",7]}"#
        let decoded = try JSONDecoder().decode(ClaudeNotes.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.people.first?.speaker, "speaker 9")
        XCTAssertEqual(decoded.actionItems.first?.ownerSpeaker, "Speaker 9")
        XCTAssertEqual(decoded.present, ["Mateusz", "Milena"])
        XCTAssertTrue(decoded.markdown(language: "en").contains("### Speaker 9 (probably Mateusz)"))
    }

    // MARK: Checks against the meeting

    func testAGuessStaysOneOnlyForAVoiceThatIsStillUnnamed() {
        let meeting = huddle()
        var checked = ClaudeNotes(tldr: "x", people: [
            .init(name: "Mateusz", status: ["a"], speaker: "speaker 9"),
            .init(name: "Olga", status: ["a"], speaker: "Speaker 7"),          // no such voice in the transcript
            .init(name: "Paweł Nowak", status: ["a"], speaker: "Speaker 2"),   // the user is "You", never a remote voice
            .init(name: "Speaker 2", status: ["a"], speaker: "Speaker 2"),
        ], decisions: [], actionItems: [])
        checked.checkGuesses(for: meeting)
        XCTAssertEqual(checked.people.map(\.name), ["Mateusz", "Olga", "Paweł Nowak", "Speaker 2"])
        XCTAssertEqual(checked.people.map(\.speaker), ["Speaker 9", nil, nil, nil])
    }

    func testRefineKeepsAGuessedOwnerWithItsVoice() {
        let meeting = huddle()
        let items = ActionItemRules.refine([
            SummaryActionItem(action: "Send the report", owner: "Mateusz", ownerSpeaker: "Speaker 9"),
            SummaryActionItem(action: "Book the room", owner: "Milena (Speaker 2)"),
            SummaryActionItem(action: "Review the budget", owner: "Anna Kowalska"),
            SummaryActionItem(action: "Fix the door", owner: "Speaker 2", ownerSpeaker: "Speaker 2"),
            SummaryActionItem(action: "Call the bank", owner: "Zenon", ownerSpeaker: "Speaker 9"),   // a name the call never said
        ], meeting: meeting, knownPeople: [])
        XCTAssertEqual(items.map(\.owner), ["Mateusz", "Milena", "Anna Kowalska", "Unassigned", "Unassigned"])
        XCTAssertEqual(items.map(\.ownerSpeaker), ["Speaker 9", "Speaker 2", nil, nil, nil])
        let markdown = ClaudeNotes(tldr: "x", people: [], decisions: [], actionItems: items.map(ClaudeNotes.ActionItem.init)).markdown(language: "en")
        XCTAssertTrue(markdown.contains("- [ ] Speaker 2 (probably Milena): Book the room"), markdown)
        XCTAssertTrue(markdown.contains("- [ ] Unassigned: Fix the door"), markdown)
    }

    func testTheLongMeetingPathMarksGuessedOwnersToo() {
        let item = SummaryActionItem(action: "Book the room", owner: "Milena", ownerSpeaker: "Speaker 2")
        let rendered = StructuredSummary(summary: "s", keyPoints: [], decisions: [], actionItems: [StructuredSummary.ActionItem(item)])
        XCTAssertTrue(rendered.markdown(headings: SummaryHeadings(language: "pl")).contains("- [ ] Speaker 2 (prawdopodobnie Milena): Book the room"))
        XCTAssertEqual(StructuredSummary.ActionItem(item).structured.ownerSpeaker, "Speaker 2")
    }

    // MARK: Naming the voice later

    private func summarized(_ meeting: Meeting, language: String = "en") -> Meeting {
        var meeting = meeting
        var notes = notes()
        notes.present = ["Mateusz", "Milena"]
        notes.checkGuesses(for: meeting)
        let items = ActionItemRules.refine(notes.actionItems.map(\.structured), meeting: meeting, knownPeople: [])
        notes.actionItems = items.map(ClaudeNotes.ActionItem.init)
        meeting.summary = MeetingSummary(markdown: notes.markdown(language: language), model: "claude", actionItems: items)
        meeting.heardAttendees = notes.heardAttendees(in: meeting, known: [])
        return meeting
    }

    func testNamingTheVoiceDropsTheGuessEverywhere() throws {
        for language in ["en", "pl"] {
            var meeting = summarized(huddle(language: language), language: language)
            XCTAssertEqual(meeting.heardAttendees, [HeardAttendee(name: "Mateusz", speaker: "Speaker 9"), HeardAttendee(name: "Milena")])
            _ = try MeetingEdit.assignSpeaker(speaker: "Speaker 9", name: "Mateusz Olga").apply(to: &meeting)
            let markdown = try XCTUnwrap(meeting.summary?.markdown)
            XCTAssertTrue(markdown.contains("### Mateusz Olga\n"), markdown)
            XCTAssertTrue(markdown.contains("- [ ] Mateusz Olga: Send the report"), markdown)
            XCTAssertFalse(markdown.contains("Speaker 9"), markdown)
            XCTAssertFalse(markdown.lowercased().contains("pro"), "no guess word left: \(markdown)")
            XCTAssertEqual(meeting.summary?.actionItems?.first?.owner, "Mateusz Olga")
            XCTAssertNil(meeting.summary?.actionItems?.first?.ownerSpeaker)
            // The heard-only entry of that voice gives way to the confirmed attendee.
            XCTAssertEqual(meeting.attendees, ["Anna Kowalska", "Mateusz Olga"])
            XCTAssertEqual(meeting.heardAttendees, [HeardAttendee(name: "Milena")])
        }
    }

    func testNamingTheVoiceAsSomeoneElseThanTheGuess() throws {
        var meeting = summarized(huddle())
        _ = try MeetingEdit.assignSpeaker(speaker: "Speaker 9", name: "Tomek Lis").apply(to: &meeting)
        let markdown = try XCTUnwrap(meeting.summary?.markdown)
        XCTAssertTrue(markdown.contains("### Tomek Lis\n"), markdown)
        XCTAssertTrue(markdown.contains("- [ ] Tomek Lis: Send the report"), markdown)
        XCTAssertFalse(markdown.contains("Mateusz"), markdown)
        XCTAssertEqual(meeting.heardOnlyNames, ["Milena"])
    }

    func testAGuessWithAWordOfAnotherLanguageIsRenamedInHeadingsAndOwners() {
        let german = "## Zusammenfassung\nx\n\n### Speaker 9 (vermutlich Mateusz)\n- a\n\n## Aufgaben\n- [x] Speaker 9 (vermutlich Mateusz): Bericht senden (Freitag)\n- [ ] Speaker 91 (vermutlich Ola): Raum buchen"
        let renamed = GuessedName.naming("Speaker 9", as: "Mateusz Olga", in: german)
        XCTAssertTrue(renamed.contains("### Mateusz Olga\n"), renamed)
        XCTAssertTrue(renamed.contains("- [x] Mateusz Olga: Bericht senden (Freitag)"), renamed)
        XCTAssertTrue(renamed.contains("- [ ] Speaker 91 (vermutlich Ola): Raum buchen"), "another voice stays: \(renamed)")
    }

    func testMeetingsSavedWithTheOldFormStillShowAndRename() throws {
        var meeting = huddle()
        let old = "## Summary\nJarek (Speaker 2) reported.\n\n## By person\n\n### Jarek (Speaker 2)\n- Reported\n\n### Mateusz Olga (Speaker 9)\n- Sends\n\n## Action items\n- [x] Jarek (Speaker 2): Book the room (Friday)\n- [ ] Speaker 9: Send the report"
        meeting.summary = MeetingSummary(markdown: old, model: "claude", actionItems: [
            SummaryActionItem(action: "Book the room", owner: "Jarek (Speaker 2)"), SummaryActionItem(action: "Send the report", owner: "Speaker 9"),
        ])
        let json = try JSONEncoder().encode(meeting)
        var loaded = try JSONDecoder().decode(Meeting.self, from: json)
        XCTAssertEqual(loaded.summary?.markdown, old, "shown as saved")
        XCTAssertEqual(ActionItem.parse(old).map(\.done), [true, false])
        _ = try MeetingEdit.assignSpeaker(speaker: "Speaker 2", name: "Jarek Wilk").apply(to: &loaded)
        let markdown = try XCTUnwrap(loaded.summary?.markdown)
        XCTAssertTrue(markdown.contains("\nJarek Wilk reported."), markdown)
        XCTAssertTrue(markdown.contains("### Jarek Wilk\n"), markdown)
        XCTAssertTrue(markdown.contains("- [x] Jarek Wilk: Book the room (Friday)"), markdown)
        XCTAssertTrue(markdown.contains("### Mateusz Olga (Speaker 9)"), "another voice stays")
        XCTAssertEqual(loaded.summary?.actionItems?.map(\.owner), ["Jarek Wilk", "Speaker 9"])
        _ = try MeetingEdit.assignSpeaker(speaker: "Speaker 9", name: "Mateusz Olga").apply(to: &loaded)
        XCTAssertTrue(loaded.summary?.markdown.contains("### Mateusz Olga\n") == true)
        XCTAssertTrue(loaded.summary?.markdown.contains("- [ ] Mateusz Olga: Send the report") == true)
    }

    // MARK: Check boxes

    func testTicksSurviveTheMarkedOwner() throws {
        var meeting = summarized(huddle())
        _ = try MeetingEdit.setActionItem(item: "1", done: true).apply(to: &meeting)
        let ticked = try XCTUnwrap(meeting.summary?.markdown)
        XCTAssertTrue(ticked.contains("- [x] Speaker 9 (probably Mateusz): Send the report"), ticked)
        XCTAssertEqual(ActionItem.parse(ticked).map(\.done), [true, false])
        XCTAssertEqual(ActionItem.parse(ticked).first?.text, "Speaker 9 (probably Mateusz): Send the report")
        // A rewrite, before or after the voice got its name, keeps the tick.
        let fresh = summarized(huddle()).summary!.markdown
        XCTAssertTrue(ActionItem.carryingDone(from: ticked, into: fresh).contains("- [x] Speaker 9 (probably Mateusz): Send the report"))
        let named = fresh.replacingOccurrences(of: "Speaker 9 (probably Mateusz)", with: "Mateusz Olga")
        XCTAssertTrue(ActionItem.carryingDone(from: ticked, into: named).contains("- [x] Mateusz Olga: Send the report"))
        // Tidying a stored summary leaves the owner whole.
        XCTAssertEqual(Summarizer.tidyActionItems(ticked), ticked)
        XCTAssertEqual(try JSONDecoder().decode(MeetingSummary.self, from: JSONEncoder().encode(meeting.summary!)).markdown, ticked)
    }

    // MARK: Heard-only attendees

    func testHeardNamesAreListedOnceAndNeverAsAttendees() {
        var meeting = huddle(attendees: ["Anna Kowalska", "Jarek Wilk"])
        let heard = HeardAttendee.list(
            guesses: [(name: "Mateusz", speaker: "Speaker 9"), (name: "Anna Kowalska", speaker: nil)],
            present: ["mateusz", "Milena", "Jarek", "anna kowalska", "Paweł Nowak", "You", "Speaker 2", "Zenon", "Send a reaction", ""],
            meeting: meeting, known: ["Milena Sewerniak"])
        // Mateusz once (the guess), Milena in the roster's spelling; Jarek is the first name of one attendee, Anna is
        // an attendee, Paweł is the user, Zenon was never said, the rest are no people.
        XCTAssertEqual(heard, [HeardAttendee(name: "Mateusz", speaker: "Speaker 9"), HeardAttendee(name: "Milena Sewerniak")])
        meeting.heardAttendees = heard
        XCTAssertEqual(meeting.attendees, ["Anna Kowalska", "Jarek Wilk"], "confirmed people only")
        XCTAssertEqual(meeting.attendeesWithHeard, ["Anna Kowalska", "Jarek Wilk", "Mateusz (heard only)", "Milena Sewerniak (heard only)"])
        XCTAssertFalse(ActionItemRules.allowedOwners(meeting).contains(PersonName.key("Mateusz")))
        XCTAssertFalse(meeting.speakerCandidates(roster: []).contains("Mateusz"))
        // A first name two attendees share says nothing about which one, so it is listed.
        var two = huddle(attendees: ["Jarek Wilk", "Jarek Lis"])
        two.heardAttendees = [HeardAttendee(name: "Jarek"), HeardAttendee(name: "JAREK WILK")]
        XCTAssertEqual(two.heardOnlyNames, ["Jarek"])
        // Someone reported later is no longer heard only.
        meeting.mergeAttendees(["Mateusz Olga"])
        XCTAssertEqual(meeting.heardOnlyNames, ["Milena Sewerniak"])
    }

    func testHeardNamesShowInTheNoteTheToolsAndTheIndexAndOldFilesStillLoad() throws {
        var meeting = huddle()
        meeting.heardAttendees = [HeardAttendee(name: "Mateusz", speaker: "Speaker 9")]
        XCTAssertTrue(TranscriptFormatter.markdown(meeting).contains("- **Attendees:** Anna Kowalska, Mateusz (heard only)"))
        let frontmatter = MeetingExporter.frontmatter(meeting)
        XCTAssertTrue(frontmatter.contains("attendees: [\"Anna Kowalska\"]") || frontmatter.contains("attendees: [Anna Kowalska]"), frontmatter)
        XCTAssertTrue(frontmatter.contains("heard_only: ["), frontmatter)
        XCTAssertTrue(MCPServer.listLine(meeting).contains("| with Anna Kowalska, Mateusz (heard only)"), MCPServer.listLine(meeting))
        let entry = MeetingIndex.Entry(meeting, modified: Date())
        XCTAssertEqual(entry.meeting.attendeesWithHeard, ["Anna Kowalska", "Mateusz (heard only)"])
        XCTAssertTrue(entry.terms.contains("mateusz"))
        // Nobody reported, somebody heard: the line is still there.
        meeting.attendees = []
        XCTAssertTrue(TranscriptFormatter.markdown(meeting).contains("- **Attendees:** Mateusz (heard only)"))
        XCTAssertFalse(MeetingExporter.frontmatter(huddle()).contains("heard_only"))

        let saved = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(saved.heardAttendees, meeting.heardAttendees)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(meeting)) as? [String: Any])
        object["heardAttendees"] = nil
        let old = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.heardAttendees)
        XCTAssertEqual(old.attendeesWithHeard, [])
    }

    func testASummaryNeverSavesItsHeardList() throws {
        var summary = MeetingSummary(markdown: "x", model: "claude")
        summary.heardAttendees = [HeardAttendee(name: "Mateusz", speaker: "Speaker 9")]
        let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        XCTAssertFalse(json.contains("heardAttendees"), json)
    }
}

/// A new summary's heard-only people land on the meeting, and a summary without any clears the old ones.
@MainActor
final class HeardAttendeeSchedulerTests: XCTestCase {
    func testTheSchedulerMovesHeardPeopleFromTheSummaryToTheMeeting() async throws {
        let library = MeetingLibrary(saver: FakeSaver())
        let environment = FakeSummaryEnvironment()
        let scheduler = SummaryScheduler(library: library)
        scheduler.environment = environment
        let start = Date().addingTimeInterval(-3_600)
        let segments = (0..<5).map { TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 5, speaker: .me, text: "Line \($0)") }
        let meeting = Meeting(title: "Planning", platform: .meet, startedAt: start, endedAt: start.addingTimeInterval(600), segments: segments, status: .done)
        library.add([meeting])
        var summary = MeetingSummary(markdown: "Notes", model: "fake")
        summary.heardAttendees = [HeardAttendee(name: "Mateusz", speaker: "Speaker 9")]
        environment.summarizer.script(.success(summary))
        scheduler.summarize(meeting.id, force: true)
        for _ in 0..<50 where library.meeting(meeting.id)?.summary == nil { await settle() }
        XCTAssertEqual(library.meeting(meeting.id)?.heardAttendees, [HeardAttendee(name: "Mateusz", speaker: "Speaker 9")])
        XCTAssertEqual(library.meeting(meeting.id)?.summary?.heardAttendees, [], "kept on the meeting only")
        XCTAssertEqual(library.meeting(meeting.id)?.attendees, [], "never a confirmed attendee")

        scheduler.summarize(meeting.id, force: true)
        for _ in 0..<50 where library.meeting(meeting.id)?.heardAttendees != nil { await settle() }
        XCTAssertNil(library.meeting(meeting.id)?.heardAttendees)
    }
}
