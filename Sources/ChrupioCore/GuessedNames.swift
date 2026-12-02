import Foundation

/// A name the summary's model heard in speech and attached to a voice nobody named ("Speaker 9"). It is a guess, so
/// the summary says so: "Speaker 9 (probably Mateusz)". The text is built here from the name and the label; the model
/// only supplies the two fields.
public enum GuessedName {
    /// The built-in spellings of the guess word, for reading saved summaries back.
    static let builtInWords = [SummaryHeadings.englishProbably, SummaryHeadings.polishProbably]

    /// "Speaker 9 (probably Mateusz)".
    public static func label(speaker: String, name: String, probably: String) -> String {
        "\(speaker) (\(probably) \(name))"
    }

    /// The label as the transcript writes it ("Speaker 2") out of what the model put in a speaker field ("speaker 2",
    /// "Speaker 2, Speaker 5"): the first one, nil when there is none.
    static func speakerLabel(in text: String?) -> String? {
        guard let text, let match = text.firstMatch(of: /(?i)\bspeaker\s*(\d+)\b/) else { return nil }
        return "Speaker \(match.1)"
    }

    /// The name and the voice out of one text that holds both: "Mateusz (Speaker 9)", the form summaries had before
    /// guesses were marked, or "Speaker 9 (probably Mateusz)". `probably` adds the guess words of other languages.
    /// Nil for a plain name or a plain label.
    static func split(_ text: String, probably: [String] = []) -> (name: String, speaker: String)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let old = text.wholeMatch(of: /(?i)(.+?)\s*\(\s*(speaker\s*\d+)[^()]*\)/), let speaker = speakerLabel(in: String(old.2)) {
            let name = plain(String(old.1))
            return name.isEmpty || Summarizer.isUnknownSpeaker(name) ? nil : (name, speaker)
        }
        guard let new = text.wholeMatch(of: /(?i)(speaker\s*\d+)\s*\(([^()]+)\)/), let speaker = speakerLabel(in: String(new.1)) else { return nil }
        var name = String(new.2).trimmingCharacters(in: .whitespaces)
        // Longest first, so a word that starts with another is taken whole.
        for word in (probably + builtInWords).sorted(by: { $0.count > $1.count }) where name.lowercased().hasPrefix(word.lowercased() + " ") {
            name = String(name.dropFirst(word.count + 1))
            break
        }
        name = plain(name)
        return name.isEmpty || Summarizer.isUnknownSpeaker(name) ? nil : (name, speaker)
    }

    /// A guessed name as it goes inside the brackets: on one line, with no brackets or colon of its own (it also
    /// stands before the colon of "- [ ] Owner: task").
    static func plain(_ name: String) -> String {
        UntrustedText.inline(name, limit: 100).replacingOccurrences(of: #"[()\[\]:]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Who a "name" and its optional "speaker" field of the model's reply stand for: a plain name (speaker nil), or a
    /// name guessed for a voice. A name that already holds both ("Anna (Speaker 1)") is taken apart.
    static func resolve(name: String, speaker: String?, probably: [String] = []) -> (name: String, speaker: String?) {
        let name = StructuredSummary.clean(name)
        if let both = split(name, probably: probably) { return (both.name, both.speaker) }
        guard let label = speakerLabel(in: speaker), !name.isEmpty, !Summarizer.isUnknownSpeaker(name) else { return (name, nil) }
        return (plain(name), label)
    }

    /// `resolve`, checked against the meeting: a guess stays one only for a voice of this transcript that still has
    /// no name, and never for the user, who is "You" and no remote voice.
    static func resolve(name: String, speaker: String?, meeting: Meeting, probably: [String] = []) -> (name: String, speaker: String?) {
        let who = resolve(name: name, speaker: speaker, probably: probably)
        guard let label = who.speaker else { return who }
        let isUser = who.name.lowercased() == "you" || meeting.isSelf(who.name)
        return meeting.unnamedSpeakerLabels.contains(label) && !isUser ? who : (who.name, nil)
    }

    /// The text shown for `resolve`'s answer.
    static func shown(_ who: (name: String, speaker: String?), probably: String) -> String {
        who.speaker.map { label(speaker: $0, name: who.name, probably: probably) } ?? who.name
    }

    /// `markdown` once the voice `speaker` got the real `name`: a heading or task owner that guessed at the voice
    /// ("Speaker 9 (probably Mateusz)", or "Mateusz (Speaker 9)" in older summaries) becomes the plain name, the guess
    /// dropped; every other mention of the label becomes the name too.
    static func naming(_ speaker: String, as name: String, in markdown: String) -> String {
        let key = PersonName.key(speaker)
        func isGuess(_ text: String) -> Bool { split(text).map { PersonName.key($0.speaker) == key } ?? false }
        let lines = markdown.components(separatedBy: "\n").map { line -> String in
            if let heading = line.wholeMatch(of: /(\s*#{1,6}\s+)(.+)/), isGuess(String(heading.2)) { return "\(heading.1)\(name)" }
            if let item = line.wholeMatch(of: /(\s*[-*+]\s+\[[ xX]\]\s+)([^:]{1,120})(:\s.*)/), isGuess(String(item.2)) { return "\(item.1)\(name)\(item.3)" }
            return line
        }
        var text = lines.joined(separator: "\n")
        let label = NSRegularExpression.escapedPattern(for: speaker)
        let words = builtInWords.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        // A guess written inside a sentence in a built-in language.
        text = replacing("(?<![\\p{L}\\p{N}])" + label + "\\s*\\((?:" + words + ") [^()\\n]+\\)", options: [.caseInsensitive], in: text) { _ in name }
        // "Jarek (Speaker 2) reported…" in older summaries: the guessed first name gives way to the real name it is
        // part of. A different guess stays, with the label in its brackets renamed below.
        let nameWords = PersonName.key(name).split(separator: " ").map(String.init)
        text = replacing("((?:\\p{Lu}[\\p{L}\\p{M}'’-]*)(?: \\p{Lu}[\\p{L}\\p{M}'’-]*){0,2}) \\(" + label + "\\)", options: [], in: text) { groups in
            let guessed = PersonName.key(groups[1]).split(separator: " ").map(String.init)
            return guessed.allSatisfy(nameWords.contains) ? name : nil
        }
        return MeetingEdit.replacingLabel(speaker, with: name, in: text)
    }

    /// Every match of `pattern` replaced by what `replacement` returns for its groups; nil keeps the match.
    private static func replacing(_ pattern: String, options: NSRegularExpression.Options, in text: String,
                                  with replacement: ([String]) -> String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let groups = (0..<match.numberOfRanges).map { index in Range(match.range(at: index), in: text).map { String(text[$0]) } ?? "" }
            guard let new = replacement(groups), let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: new)
        }
        return result
    }
}

/// Someone the call page never reported but the summary heard in the call: a name guessed for an unnamed voice, or a
/// person the speech shows was present. Kept apart from `Meeting.attendees`, which only holds confirmed people.
public struct HeardAttendee: Codable, Sendable, Hashable {
    public var name: String
    /// The unnamed voice ("Speaker 9") the name was guessed for; nil for someone only said to be present.
    public var speaker: String?

    public init(name: String, speaker: String? = nil) {
        self.name = name
        self.speaker = speaker
    }

    /// Written after a heard-only name wherever attendees are listed: "Mateusz (heard only)".
    public static let mark = "heard only"

    /// The list for a new summary: `guesses` (names the summary attached to unnamed voices) first, then `present`
    /// (names the model says were in the call). Kept only when the name was said in the call, is a person, is not the
    /// user and is not an attendee already; each person once, in the spelling `known` people have.
    static func list(guesses: [(name: String, speaker: String?)], present: [String], meeting: Meeting, known: [String]) -> [HeardAttendee] {
        let spoken = ActionItemRules.nameWords(meeting)
        let roster = ActionItemRules.knownPeople(meeting, extra: known)
        var result: [HeardAttendee] = []
        let candidates: [(name: String, speaker: String?)] = guesses.filter { $0.speaker != nil } + present.map { (name: $0, speaker: nil) }
        for candidate in candidates {
            let said = GuessedName.plain(PersonName.stripMarkers(candidate.name))
            guard !said.isEmpty, !Meeting.isUIText(said), !Summarizer.isUnknownSpeaker(said), said.lowercased() != "you",
                  !SummaryHeadings.isUnassigned(said) else { continue }
            let name = ActionItemRules.snapOwner(said, known: roster)
            guard ActionItemRules.isNamed(said, in: spoken) || ActionItemRules.isNamed(name, in: spoken),
                  !meeting.isSelf(name), !meeting.isSelf(said), !meeting.isReported(name) else { continue }
            // "Mateusz" and "Mateusz Olga" are one person; the first entry stays, with the voice when either has one.
            if let index = result.firstIndex(where: { Meeting.sameOrFirstName($0.name, name) || Meeting.sameOrFirstName(name, $0.name) }) {
                if result[index].speaker == nil { result[index].speaker = candidate.speaker }
                if name.count > result[index].name.count { result[index].name = name }
                continue
            }
            result.append(HeardAttendee(name: name, speaker: candidate.speaker))
        }
        return result
    }
}

extension Meeting {
    /// The "Speaker N" labels of this transcript: voices nobody named.
    var unnamedSpeakerLabels: Set<String> {
        Set(segments.compactMap { segment -> String? in
            if case .remote(let label?) = segment.speaker, Meeting.isUnnamedSpeaker(label) { label } else { nil }
        })
    }

    /// `short` is `full`, or a single first name that `full` starts with ("Mateusz" for "Mateusz Olga").
    static func sameOrFirstName(_ short: String, _ full: String) -> Bool {
        let short = PersonName.key(short), full = PersonName.key(full)
        return short == full || (!short.contains(" ") && full.hasPrefix(short + " "))
    }

    /// `name` is already among the attendees: the same name in any case, or the first name of exactly one of them.
    public func isReported(_ name: String) -> Bool {
        let key = PersonName.key(name)
        if attendees.contains(where: { PersonName.key($0) == key }) { return true }
        return !key.contains(" ") && attendees.filter { PersonName.key($0).hasPrefix(key + " ") }.count == 1
    }

    /// The heard-only people to show after the attendees: none that has become an attendee or is the user.
    public var heardOnlyNames: [String] {
        var seen = Set<String>()
        return (heardAttendees ?? []).map(\.name).filter { !isReported($0) && !isSelf($0) && seen.insert(PersonName.key($0)).inserted }
    }

    /// Attendees as plain text for notes and tools: the reported ones, then "Mateusz (heard only)".
    public var attendeesWithHeard: [String] {
        attendees + heardOnlyNames.map { "\($0) (\(HeardAttendee.mark))" }
    }

    /// The voice `speaker` got a real name: the name guessed for it is no longer listed as heard only.
    mutating func dropHeard(for speaker: String) {
        let key = PersonName.key(speaker)
        heardAttendees = heardAttendees?.filter { $0.speaker.map { PersonName.key($0) != key } ?? true }
        if heardAttendees?.isEmpty == true { heardAttendees = nil }
    }
}
