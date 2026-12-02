import XCTest
@testable import ChrupioCore

/// Summary headings for meetings that are neither English nor Polish, and the Parakeet setting's audience.
final class SummaryHeadingsLanguageTests: XCTestCase {
    private let german = ["summary": "Zusammenfassung", "people": "Nach Person", "key_points": "Kernpunkte", "decisions": "Entscheidungen",
                          "tasks": "Aufgaben", "blocker": "Blocker", "next": "Als Nächstes", "none": "Nichts erfasst"]

    func testTheEmptyListLineFollowsTheMeetingLanguage() throws {
        var notes = ClaudeNotes(tldr: "Kurz.", people: [], decisions: ["Nichts erfasst."], actionItems: [])
        notes.headings = german
        let markdown = notes.markdown(language: "de")
        XCTAssertEqual(markdown, "## Zusammenfassung\nKurz.\n\n## Nach Person\n- Nichts erfasst\n\n## Entscheidungen\n- Nichts erfasst\n\n## Aufgaben\n- Nichts erfasst")
        XCTAssertFalse(markdown.contains("None recorded"))
        XCTAssertTrue(ActionItem.parse(markdown).isEmpty)

        // Built in for English and Polish, whatever the model sends.
        XCTAssertTrue(notes.markdown(language: "en").hasSuffix("## Action items\n- None recorded"))
        XCTAssertTrue(notes.markdown(language: "pl").hasSuffix("## Zadania\n- Brak"))
        XCTAssertTrue(try XCTUnwrap(SummaryHeadings.translationRule(language: "de")).contains(#""none" ("None recorded""#))
        let keys = ((SummaryHeadings.schema["properties"] as? [String: Any]) ?? [:]).keys
        XCTAssertTrue(keys.contains("none"))

        // Left out or unusable: English, like the headings.
        notes.headings?["none"] = "**Nichts**\n- [ ] x"
        XCTAssertTrue(notes.markdown(language: "de").hasSuffix("## Aufgaben\n- None recorded"))
        notes.headings?["none"] = nil
        XCTAssertTrue(notes.markdown(language: "de").hasSuffix("## Aufgaben\n- None recorded"))

        // The other summary shape uses the same line.
        var structured = StructuredSummary(summary: "Kurz.", keyPoints: ["Punkt"], decisions: [], actionItems: [])
        structured.headings = german
        let headings = SummaryHeadings(language: "de").applying(structured.headings, language: "de")
        XCTAssertTrue(structured.markdown(headings: headings).hasSuffix("## Entscheidungen\n- Nichts erfasst\n\n## Aufgaben\n- Nichts erfasst"))
    }

    func testTheEmptyChecklistCleanUpKnowsTheTranslatedLine() {
        XCTAssertEqual(Summarizer.tidy("## Action items\n- [ ] Unassigned: None recorded\n* [ ] brak", none: "Brak"), "## Action items\n- Brak\n- Brak")
        XCTAssertEqual(Summarizer.tidy("## Aufgaben\n- [ ] Nichts erfasst.\n- [ ] Anna: Nichts erfasst", none: "Nichts erfasst"), "## Aufgaben\n- Nichts erfasst\n- Nichts erfasst")
        XCTAssertEqual(Summarizer.tidy("## Decisions\n- None recorded", none: "Brak"), "## Decisions\n- Brak", "a free-text summary's English line is shown in the meeting's language")
        XCTAssertEqual(Summarizer.tidy("## Decisions\n- None recorded"), "## Decisions\n- None recorded")

        func index(_ markdown: String, none: String? = nil) -> Int? {
            SummaryHeadings.actionItemsHeadingIndex(in: markdown.components(separatedBy: "\n"), none: none)
        }
        XCTAssertEqual(index("## Podsumowanie\nKrótko.\n\n## Zadania po spotkaniu\n- Brak"), 3)
        XCTAssertEqual(index("## Zusammenfassung\nKurz.\n\n## Aufgaben\n- Nichts erfasst", none: "Nichts erfasst"), 3)
        XCTAssertNil(index("## Zusammenfassung\nKurz.\n\n## Entscheidungen\n- Freitag liefern", none: "Nichts erfasst"))
        let german = "## Zusammenfassung\nKurz.\n\n## Aufgaben\n- [ ] Anna: Bericht senden"
        XCTAssertTrue(ActionItemRules.clearingActionItems(german, none: "Nichts erfasst").hasSuffix("## Aufgaben\n- Nichts erfasst"))
    }

    func testAGermanSummaryIsGermanThroughout() throws {
        let reply = """
        {"tldr": "Kurz.", "people": [{"name": "Anna", "status": ["Bericht"], "blockers": ["Kein Zugang"], "next_steps": ["Testen"]}],
         "decisions": ["Release am Freitag"], "action_items": [{"action": "Bericht senden", "owner": "Anna"}],
         "headings": \(String(decoding: try JSONSerialization.data(withJSONObject: german), as: UTF8.self))}
        """
        let notes = try XCTUnwrap(ClaudeNotes.decode(reply))
        let markdown = notes.markdown(language: "de")
        XCTAssertTrue(markdown.hasPrefix("## Zusammenfassung\nKurz.\n\n## Nach Person"), markdown)
        XCTAssertTrue(markdown.contains("- **Blocker:** Kein Zugang"))
        XCTAssertTrue(markdown.contains("- **Als Nächstes:** Testen"))
        XCTAssertTrue(markdown.contains("## Entscheidungen\n- Release am Freitag"))
        XCTAssertTrue(markdown.contains("## Aufgaben\n- [ ] Anna: Bericht senden"))
        for english in ["Summary", "Decisions", "Action items", "By person"] { XCTAssertFalse(markdown.contains("## " + english), english) }
        XCTAssertEqual(ActionItem.parse(markdown).map(\.text), ["Anna: Bericht senden"])
        // A short call's checklist is found under a heading the app has never seen.
        XCTAssertTrue(ActionItemRules.clearingActionItems(markdown).hasSuffix("## Aufgaben\n- None recorded"))
    }

    func testBuiltInLanguagesIgnoreTheModelsHeadings() {
        var notes = ClaudeNotes(tldr: "Short.", people: [], decisions: [], actionItems: [])
        notes.headings = german
        XCTAssertTrue(notes.markdown(language: "en").hasPrefix("## Summary\n"))
        XCTAssertTrue(notes.markdown(language: "pl").hasPrefix("## Podsumowanie\n"))
        XCTAssertNil(SummaryHeadings.translationRule(language: "en"))
        XCTAssertNil(SummaryHeadings.translationRule(language: "pl"))
        XCTAssertNotNil(SummaryHeadings.translationRule(language: "de"))
        XCTAssertNotNil(SummaryHeadings.translationRule(language: nil), "an undetected language is the model's to name")
    }

    func testTheRuleNamesTheTemplatesOwnHeading() throws {
        XCTAssertTrue(try XCTUnwrap(SummaryHeadings.translationRule(language: "de", template: .standup)).contains(#""people" ("Updates")"#))
        XCTAssertTrue(try XCTUnwrap(SummaryHeadings.translationRule(language: "de")).contains(#""people" ("By person")"#))
    }

    func testMissingOrUnusableHeadingsStayEnglish() {
        let base = SummaryHeadings(language: "de")
        XCTAssertEqual(base.applying(nil, language: "de"), base)
        let odd = base.applying(["summary": "  ## Zusammenfassung:\n", "decisions": "", "tasks": String(repeating: "x", count: 41),
                                 "people": "[link](http://x)", "next": "**Weiter**"], language: "de")
        XCTAssertEqual(odd.summary, "Zusammenfassung", "marks and the colon are trimmed")
        XCTAssertEqual(odd.decisions, "Decisions")
        XCTAssertEqual(odd.actionItems, "Action items")
        XCTAssertEqual(odd.people, "By person", "Markdown inside a heading is refused")
        XCTAssertEqual(odd.next, "Weiter")
        XCTAssertEqual(odd.keyPoints, "Key points")
    }

    func testAMalformedHeadingsFieldDoesNotLoseTheSummary() throws {
        let notes = try XCTUnwrap(ClaudeNotes.decode(#"{"tldr": "Kurz.", "people": [], "decisions": [], "action_items": [], "headings": ["a", "b"]}"#))
        XCTAssertNil(notes.headings)
        XCTAssertTrue(notes.markdown(language: "de").hasPrefix("## Summary\nKurz."))
    }

    func testTheSchemasOfferHeadingsWithoutRequiringThem() throws {
        for json in [ClaudeNotes.schemaJSON, ClaudeNotes.schemaWithTitleJSON, StructuredSummary.schemaJSON, StructuredSummary.notesSchemaJSON] {
            let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            XCTAssertNotNil((schema["properties"] as? [String: Any])?["headings"])
            XCTAssertFalse((schema["required"] as? [String] ?? []).contains("headings"))
        }
    }

    func testTheChecklistHeadingIsFoundOnlyWhereItIsOne() {
        func index(_ markdown: String) -> Int? { SummaryHeadings.actionItemsHeadingIndex(in: markdown.components(separatedBy: "\n")) }
        XCTAssertEqual(index("## Résumé\nCourt.\n\n## Tâches\n- [ ] Anna: Envoyer\n- [x] Tom: Tester"), 3)
        XCTAssertEqual(index("## Résumé\nCourt.\n\n## Tâches\n- None recorded"), 3)
        XCTAssertEqual(index("## Action items\n- [ ] a\n\n## Notes\ntext"), 0, "a built-in heading wins wherever it is")
        XCTAssertNil(index("## Résumé\nCourt.\n\n## Décisions\n- Livrer vendredi"), "a plain list is not a checklist")
        XCTAssertNil(index("no headings"))
        let untouched = "## Résumé\nCourt.\n\n## Décisions\n- Livrer vendredi"
        XCTAssertEqual(ActionItemRules.clearingActionItems(untouched), untouched)
    }

    func testParakeetIsOnlyForUsersWithPolishAmongTheirLanguages() {
        XCTAssertFalse(EngineRouting.parakeetIsRelevant(language: "auto", usualLanguage: "", systemLanguages: ["en-US", "de-DE"]))
        XCTAssertFalse(EngineRouting.parakeetIsRelevant(language: "de", usualLanguage: "de", systemLanguages: []))
        XCTAssertTrue(EngineRouting.parakeetIsRelevant(language: "pl", usualLanguage: "", systemLanguages: ["en-US"]))
        XCTAssertTrue(EngineRouting.parakeetIsRelevant(language: "auto", usualLanguage: "pl", systemLanguages: ["en-US"]))
        XCTAssertTrue(EngineRouting.parakeetIsRelevant(language: "auto", usualLanguage: "", systemLanguages: ["en-GB", "pl-PL"]))
        XCTAssertTrue(EngineRouting.parakeetIsRelevant(language: "auto", usualLanguage: "", systemLanguages: ["pl"]))
        XCTAssertFalse(EngineRouting.parakeetIsRelevant(language: "auto", usualLanguage: "", systemLanguages: ["pt-PL"]), "the region is not the language")
    }

    func testTheNoOwnerLabelFollowsTheMeetingLanguage() throws {
        var notes = ClaudeNotes(tldr: "Kurz.", people: [], decisions: [],
                                actionItems: [.init(owner: "Unassigned", task: "VPN prüfen"), .init(owner: "Others", task: "Logs lesen"),
                                              .init(owner: "", task: "Bericht senden", due: "Freitag"), .init(owner: "Anna", task: "Deck senden")])
        notes.headings = german.merging(["unassigned": "Nicht zugewiesen"]) { $1 }
        func owners(_ markdown: String) -> [String] { ActionItem.parse(markdown).map { String($0.text.prefix { $0 != ":" }) } }
        XCTAssertEqual(owners(notes.markdown(language: "de")), ["Nicht zugewiesen", "Nicht zugewiesen", "Nicht zugewiesen", "Anna"])
        XCTAssertTrue(notes.markdown(language: "de").contains("- [ ] Nicht zugewiesen: Bericht senden (Freitag)"))

        // Built in for English and Polish, whatever the model sends.
        XCTAssertEqual(owners(notes.markdown(language: "en")).first, "Unassigned")
        XCTAssertEqual(owners(notes.markdown(language: "pl")).first, "Nieprzypisane")

        // Left out or unusable: English, like the headings. A colon would end the owner early.
        for bad in [nil, "**Nicht**\n- [ ] x", "Nicht: zugewiesen", String(repeating: "x", count: 41), " "] {
            notes.headings?["unassigned"] = bad
            XCTAssertEqual(owners(notes.markdown(language: "de")).first, "Unassigned", bad ?? "nil")
        }
        XCTAssertTrue(try XCTUnwrap(SummaryHeadings.translationRule(language: "de")).contains(#""unassigned" ("Unassigned""#))
        XCTAssertNotNil((SummaryHeadings.schema["properties"] as? [String: Any])?["unassigned"])

        // The other summary shape and free-text summaries use the same label.
        var structured = StructuredSummary(summary: "Kurz.", keyPoints: [], decisions: [],
                                           actionItems: [.init(owner: "Unassigned", task: "VPN prüfen", due: nil), .init(owner: "Nieprzypisane", task: "Logs lesen", due: nil)])
        structured.headings = ["unassigned": "Nicht zugewiesen"]
        let headings = SummaryHeadings(language: "de").applying(structured.headings, language: "de")
        XCTAssertTrue(structured.markdown(headings: headings).hasSuffix("- [ ] Nicht zugewiesen: VPN prüfen\n- [ ] Nicht zugewiesen: Logs lesen"))
        XCTAssertTrue(structured.markdown(headings: SummaryHeadings(language: "pl")).hasSuffix("- [ ] Nieprzypisane: VPN prüfen\n- [ ] Nieprzypisane: Logs lesen"))
        XCTAssertEqual(Summarizer.tidy("- [ ] Unassigned: plan\n- [x] Others: review\n- [ ] Anna: ship", none: "Brak", unassigned: "Nieprzypisane"),
                       "- [ ] Nieprzypisane: plan\n- [x] Nieprzypisane: review\n- [ ] Anna: ship")
        XCTAssertEqual(Summarizer.tidy("- [ ] Unassigned: plan\n- [ ] Others: review"), "- [ ] Unassigned: plan\n- [ ] Unassigned: review")
    }

    func testOldEnglishAndTranslatedLabelsBothRoundTrip() throws {
        // Ticking, carrying ticks into a rewrite and the unnamed-voice banner work whatever the label says.
        let old = "## Action items\n- [x] Unassigned: Send the deck\n- [ ] Anna: Ship"
        let new = "## Zadania\n- [ ] Nieprzypisane: Send the deck\n- [ ] Anna: Ship"
        XCTAssertEqual(ActionItem.carryingDone(from: old, into: new), "## Zadania\n- [x] Nieprzypisane: Send the deck\n- [ ] Anna: Ship")
        let german = "## Aufgaben\n- [ ] Nicht zugewiesen: Deck senden (Freitag)"
        let item = try XCTUnwrap(ActionItem.parse(german).first)
        XCTAssertEqual(ActionItem.setting(item, done: true, in: german), "## Aufgaben\n- [x] Nicht zugewiesen: Deck senden (Freitag)")
        XCTAssertEqual(ActionItemRules.clearingActionItems(german, none: "Nichts erfasst"), "## Aufgaben\n- Nichts erfasst")

        var meeting = Meeting(title: "Call", platform: .meet)
        meeting.segments = [TranscriptSegment(start: 0, end: 70, speaker: .remote("Speaker 2"), text: "Someone should send the deck.")]
        for markdown in ["- [ ] Unassigned: Send the deck", "- [ ] Nieprzypisane: Wysłać prezentację"] {
            meeting.summary = MeetingSummary(markdown: markdown, model: "claude")
            XCTAssertEqual(meeting.unnamedSpeakersBlockingOwners, ["Speaker 2"], markdown)
        }
        meeting.summary = MeetingSummary(markdown: "- [ ] Nicht zugewiesen: Deck senden", model: "claude", actionItems: [SummaryActionItem(action: "Deck senden", owner: "Unassigned")])
        XCTAssertEqual(meeting.unnamedSpeakersBlockingOwners, ["Speaker 2"], "a translated label is found through the saved items")
        XCTAssertTrue(SummaryHeadings.isUnassigned("unassigned") && SummaryHeadings.isUnassigned("Nieprzypisane") && !SummaryHeadings.isUnassigned("Anna"))
    }
}
