import Foundation

/// How a summary is written for a kind of meeting: extra guidance for the prompt and the heading of the per-person
/// section. Picked by hand in the meeting window, or from the title by a few plain keyword rules.
public enum SummaryTemplate: String, Codable, Sendable, CaseIterable, Identifiable {
    case standard = "default"
    case standup
    case oneOnOne = "one-on-one"
    case clientCall = "client-call"
    case interview

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: "Default"
        case .standup: "Standup"
        case .oneOnOne: "1:1"
        case .clientCall: "Client call"
        case .interview: "Interview"
        }
    }

    /// The template saved on the meeting, or one picked from its title.
    public static func resolved(for meeting: Meeting) -> SummaryTemplate {
        meeting.summaryTemplate.flatMap(SummaryTemplate.init(rawValue:)) ?? auto(title: meeting.title)
    }

    /// Conservative on purpose: only titles that say what the meeting is ("Daily standup", "1:1 Anna", "Interview
    /// – backend") pick a template; everything else, huddles and client names included, gets the default.
    public static func auto(title: String) -> SummaryTemplate {
        let lower = title.lowercased()
        func has(_ pattern: String) -> Bool { lower.range(of: pattern, options: .regularExpression) != nil }
        if has(#"\b(?:stand-?up|daily|daily scrum)\b"#) { return .standup }
        if has(#"(?:^|[^\d])1\s*(?::|on|-on-)\s*1(?:$|[^\d])|\bone[- ]on[- ]one\b"#) { return .oneOnOne }
        if has(#"\b(?:interview|rozmowa rekrutacyjna|rekrutacja)\b"#) { return .interview }
        return .standard
    }

    /// Added to the system prompt after the fixed rules; nil for the default, which is the prompt as it is.
    public var guidance: String? {
        switch self {
        case .standard:
            nil
        case .standup:
            """
            This meeting is a standup. Keep "tldr" to one or two sentences about the team's overall state. In "people", \
            give every person who reported an entry, even a short one: yesterday/today work as "status", anything \
            stopping them as "blockers". Decisions are rare in a standup; list only explicit ones.
            """
        case .oneOnOne:
            """
            This meeting is a one-on-one between two people. In "people", one entry per person with the topics \
            they raised (feedback, growth, concerns, plans) as "status" and their concerns as "blockers". \
            Report personal topics briefly and neutrally. "decisions" holds what the two agreed.
            """
        case .clientCall:
            """
            This meeting is a call with a client. In "tldr", say what the client wanted and where things stand. \
            In "people", put the client's side first: their requests, questions and concerns as "status", their \
            objections or risks as "blockers". "decisions" holds what was agreed with the client (scope, dates, \
            prices). Action items are commitments made to the client or by the client.
            """
        case .interview:
            """
            This meeting is a job interview. In "tldr", name the role if said and the overall impression without \
            judging the candidate yourself. In "people", one entry for the candidate with their experience, \
            answers and questions as "status", and one per interviewer only if they said something substantive. \
            "decisions" holds only next steps in the process that were agreed (another round, a task, a date).
            """
        }
    }
}

/// The headings of a summary and its empty-list line in the meeting's language, so a summary is in one language
/// throughout. English and Polish are built in; for any other language the model that writes the notes translates
/// them (`translationRule`), and one it leaves out or garbles stays English.
public struct SummaryHeadings: Equatable, Sendable {
    public var summary = "Summary"
    public var people = "By person"
    public var keyPoints = "Key points"
    public var decisions = "Decisions"
    public var actionItems = "Action items"
    public var blocker = "Blocker"
    public var next = "Next"
    /// The line under a section with nothing in it, written "- None recorded".
    public var none = SummaryHeadings.englishNone

    /// Written in place of an owner on a task nobody was named for: "- [ ] Unassigned: task". Only the summary's text
    /// is in the meeting's language; `SummaryActionItem.owner` is always `englishUnassigned`.
    public var unassigned = SummaryHeadings.englishUnassigned

    /// Written before a name the summary only heard in speech and attached to an unnamed voice: "Speaker 9 (probably
    /// Mateusz)".
    public var probably = SummaryHeadings.englishProbably

    public static let englishProbably = "probably"
    static let polishProbably = "prawdopodobnie"
    public static let englishNone = "None recorded"
    static let polishNone = "Brak"
    public static let englishUnassigned = "Unassigned"
    static let polishUnassigned = "Nieprzypisane"

    /// `owner` is a built-in spelling of the no-owner label, in any case.
    public static func isUnassigned(_ owner: String) -> Bool {
        let owner = owner.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        return [englishUnassigned, polishUnassigned].contains { owner.caseInsensitiveCompare($0) == .orderedSame }
    }

    public init(language: String?, template: SummaryTemplate = .standard) {
        let polish = language == "pl"
        if polish {
            summary = "Podsumowanie"; people = "Kto co robi"; keyPoints = "Najważniejsze punkty"
            decisions = "Decyzje"; actionItems = "Zadania"; blocker = "Bloker"; next = "Dalej"; none = Self.polishNone
            unassigned = Self.polishUnassigned
            probably = Self.polishProbably
        }
        switch template {
        case .standard: break
        case .standup: people = polish ? "Aktualizacje" : "Updates"
        case .oneOnOne: people = polish ? "Tematy" : "Topics"
        case .clientCall: people = polish ? "Kto co mówił" : "Who said what"
        case .interview: people = polish ? "Rozmówcy" : "Participants"
        }
    }

    /// The built-in spellings of the action items heading.
    public static let actionItemsPattern = #"^## (?:Action items|Zadania)\b"#

    /// Languages whose headings are built in and never asked from the model.
    public static func isBuiltIn(_ language: String?) -> Bool { language == "en" || language == "pl" }

    /// The reply field the model fills with translated headings and the empty-list line. Optional: a reply without it gets English headings.
    static var schema: [String: Any] { [
        "type": "object",
        "properties": Dictionary(uniqueKeysWithValues: ["summary", "people", "key_points", "decisions", "tasks", "blocker", "next", "none", "unassigned", "probably"]
            .map { ($0, ["type": "string"] as [String: Any]) }),
    ] }

    /// Asks for the headings in the notes' language; nil when they are built in. The English ones are given as the
    /// text to translate, so the template's own "people" heading is the one translated.
    static func translationRule(language: String?, template: SummaryTemplate = .standard) -> String? {
        guard !isBuiltIn(language) else { return nil }
        let english = SummaryHeadings(language: "en", template: template)
        return """
        Also fill "headings": the section headings of the notes, translated into the language the notes are written in, \
        one to three words each, no punctuation: "summary" ("\(english.summary)"), "people" ("\(english.people)"), \
        "key_points" ("\(english.keyPoints)"), "decisions" ("\(english.decisions)"), "tasks" ("\(english.actionItems)"), \
        "blocker" ("\(english.blocker)"), "next" ("\(english.next)"), "none" ("\(english.none)", the line shown under a \
        section that has nothing in it), "unassigned" ("\(english.unassigned)", shown in place of the owner of a task \
        nobody was named for), and "probably" ("\(english.probably)", one lowercase word, shown before a name that is a \
        guess: "Speaker 2 (\(english.probably) Anna)"). When the notes are in English, give the English headings. An action item's own "owner" \
        still says "\(english.unassigned)" in English.
        """
    }

    /// These headings with the model's translations put in. Built-in languages ignore them. A translation is used only
    /// when it is one short plain line, so a reply can't put Markdown or a paragraph in a heading.
    public func applying(_ translated: [String: String]?, language: String?) -> SummaryHeadings {
        guard !Self.isBuiltIn(language), let translated else { return self }
        func heading(_ key: String, _ fallback: String) -> String {
            guard let raw = translated[key] else { return fallback }
            let text = raw.components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: "#*_`:[]()<>\"'.").union(.whitespaces))
            let plain = text.rangeOfCharacter(from: CharacterSet(charactersIn: "#*_`[]<>|")) == nil
            return !text.isEmpty && text.count <= 40 && plain ? text : fallback
        }
        var result = self
        result.summary = heading("summary", summary)
        result.people = heading("people", people)
        result.keyPoints = heading("key_points", keyPoints)
        result.decisions = heading("decisions", decisions)
        result.actionItems = heading("tasks", actionItems)
        result.blocker = heading("blocker", blocker)
        result.next = heading("next", next)
        result.none = heading("none", none)
        // It stands before a colon in "- [ ] Owner: task", so one with a colon inside is not used.
        let label = heading("unassigned", unassigned)
        result.unassigned = label.contains(":") ? unassigned : label
        // It stands inside the brackets of "Speaker 2 (probably Anna)", which may be a task's owner.
        let guess = heading("probably", probably)
        result.probably = guess.rangeOfCharacter(from: CharacterSet(charactersIn: ":()")) == nil ? guess : probably
        return result
    }

    /// The line of the action items heading in a saved summary, whatever language it is in: a built-in spelling, else
    /// the last "## " section that holds only a checklist or the empty-list line (summaries end with that section).
    /// `none` is that line as the meeting's summary has it, when the caller knows it; the built-in ones always count.
    public static func actionItemsHeadingIndex(in lines: [String], none: String? = nil) -> Int? {
        if let known = lines.firstIndex(where: { $0.range(of: actionItemsPattern, options: .regularExpression) != nil }) { return known }
        let headings = lines.indices.filter { lines[$0].hasPrefix("## ") }
        guard let last = headings.last else { return nil }
        let empty = Set(([englishNone, polishNone] + [none].compactMap { $0 }).map { "- \($0)".lowercased() })
        let body = lines[(last + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let isChecklist = !body.isEmpty && body.allSatisfy { line in
            empty.contains(line.lowercased()) || line.range(of: #"^[-*] \[[ xX]\] "#, options: .regularExpression) != nil
        }
        return isChecklist ? last : nil
    }
}
