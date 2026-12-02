import XCTest
@testable import ChrupioCore

final class ActionItemOwnerTests: XCTestCase {
    func meeting() -> Meeting {
        var meeting = Meeting(title: "1:1", platform: .slack, attendees: ["Piotr Sadowski"], selfName: "Łukasz Żurek")
        meeting.segments = [TranscriptSegment(start: 0, end: 60, speaker: .me, text: "Piotr, take the export bug."),
                            TranscriptSegment(start: 60, end: 120, speaker: .remote("Anna Nowak"), text: "I'll review it."),
                            TranscriptSegment(start: 120, end: 180, speaker: .remote("Speaker 8"), text: "Sure.")]
        return meeting
    }

    func owners(_ owners: [String], knownPeople: [String] = []) -> [String] {
        let items = owners.enumerated().map { SummaryActionItem(action: "Distinct task number \($0.offset) about \($0.element)", owner: $0.element, confidence: 0.9) }
        return ActionItemRules.refine(items, meeting: meeting(), knownPeople: knownPeople).map(\.owner)
    }

    func testAttendeesNamedSpeakersSelfAndYouStay() {
        XCTAssertEqual(owners(["Piotr Sadowski", "Anna Nowak", "Łukasz Żurek", "You"]),
                       ["Piotr Sadowski", "Anna Nowak", "Łukasz Żurek", "You"])
    }

    func testUnnamedVoicesBecomeUnassigned() {
        XCTAssertEqual(owners(["Speaker 8", "mówca 3"]), ["Unassigned", "Unassigned"])
    }

    func testPeopleOnlyFromProjectContextBecomeUnassigned() {
        XCTAssertEqual(owners(["Hanna Kubiak", "Gustavo"], knownPeople: ["Hanna Kubiak"]), ["Unassigned", "Unassigned"])
    }

    func testMisspelledAttendeeIsSnappedThenAllowed() {
        XCTAssertEqual(owners(["piotr sadowski", "Sadowski Piot"]).first, "Piotr Sadowski")
    }

    func testSomeoneNamedInTheCallOwnsTheTaskWithoutBeingAnAttendee() {
        var call = meeting()
        call.segments += [TranscriptSegment(start: 180, end: 240, speaker: .me, text: "Markus, du schreibst die Hilfetexte. Marku, napiszesz też testy? Zapytam Annę i Pawła."),
                          TranscriptSegment(start: 240, end: 300, speaker: .remote("Speaker 8"), text: "The team will look at Monitoring. Marcin is away.")]
        func owner(_ name: String, knownPeople: [String] = []) -> String? {
            ActionItemRules.refine([SummaryActionItem(action: "Do the thing", owner: name, confidence: 0.9)], meeting: call, knownPeople: knownPeople).first?.owner
        }
        XCTAssertEqual(owner("Markus"), "Markus")
        XCTAssertEqual(owner("markus"), "markus", "as the model wrote it when nobody known has that name")
        XCTAssertEqual(owner("Markus", knownPeople: ["Markus Weber"]), "Markus Weber", "the project's spelling of someone named in the call")
        XCTAssertEqual(owner("Marek"), "Marek", "said as \"Marku\"")
        XCTAssertEqual(owner("Anna Lis"), "Anna Lis", "said as \"Annę\"")
        XCTAssertEqual(owner("Paweł"), "Paweł", "said as \"Pawła\"")
        XCTAssertEqual(owner("Marcus"), "Marcus", "one letter off what was heard")
        // Never said in the call: a name from the project context, or one the model made up.
        XCTAssertEqual(owner("Hanna Kubiak", knownPeople: ["Hanna Kubiak"]), "Unassigned")
        XCTAssertEqual(owner("Gustavo"), "Unassigned")
        XCTAssertEqual(owner("Mona"), "Unassigned", "\"Monitoring\" is not Mona")
        XCTAssertEqual(owner("Team"), "Unassigned", "a word said without a capital is not a name")
        // Labels keep their rules.
        for label in ["Speaker 8", "mówca 3", "Others", "inni", "Unassigned", "Nieprzypisane", "none", ""] {
            XCTAssertEqual(owner(label), "Unassigned", label)
        }
    }

    func testPromptsSayANamedPersonOwnsTheTask() {
        XCTAssertTrue(ClaudePrompts.system.contains("also when they are not among the attendees or speakers"))
        XCTAssertTrue(Prompts.speakerRule.contains("is not among the attendees or speakers"))
        XCTAssertTrue(ClaudePrompts.system.contains(#"otherwise "Unassigned". Never "Others"."#))
        XCTAssertTrue(Prompts.speakerRule.contains(#"never use "Others" as an owner"#))
    }
}
