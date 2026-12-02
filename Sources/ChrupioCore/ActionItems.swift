import Foundation

/// One follow-up task from a summary, as structured data. The summary's "## Action items" checklist is rendered
/// from these and stays the place where done states live; these keep what the checklist can't (quote, confidence).
public struct SummaryActionItem: Codable, Sendable, Hashable {
    /// Starts with a verb: "Send the deck to the client".
    public var action: String
    /// A person, a "Speaker N" label (renamed when the voice is named) or "Unassigned" (always in English here; the
    /// summary's text shows it in the meeting's language, `SummaryHeadings.unassigned`).
    public var owner: String
    /// The unnamed voice ("Speaker 9") `owner` is a guess for, when the summary only heard the name in speech; shown
    /// as "Speaker 9 (probably Mateusz)". Nil for a confirmed owner and once the voice is named.
    public var ownerSpeaker: String?
    public var deadline: String?
    /// The transcript words the task comes from.
    public var sourceQuote: String?
    /// 0-1: how sure the model is that someone committed to this.
    public var confidence: Double?
    public var tickets: [String]?
    /// The deadline as YYYY-MM-DD, worked out from the meeting's date; nil when no day was said.
    public var deadlineDate: String?

    public init(action: String, owner: String, deadline: String? = nil, sourceQuote: String? = nil, confidence: Double? = nil,
                tickets: [String]? = nil, deadlineDate: String? = nil, ownerSpeaker: String? = nil) {
        self.action = action
        self.owner = owner
        self.ownerSpeaker = ownerSpeaker
        self.deadline = deadline
        self.sourceQuote = sourceQuote
        self.confidence = confidence
        self.tickets = tickets
        self.deadlineDate = deadlineDate
    }
}

/// Rules that make action items trustworthy whichever model wrote them.
public enum ActionItemRules {
    /// Calls with less speech than this get no action items: too short for anyone to commit to anything.
    public static let minimumSpeechSeconds: TimeInterval = 60
    /// Items the model itself rates below this are left out.
    public static let minimumConfidence = 0.4
    /// Two actions at least this similar (same owner) are one task.
    static let duplicateSimilarity = 0.8

    /// Seconds in which someone was speaking; overlapping lines count once.
    public static func speechSeconds(_ meeting: Meeting) -> TimeInterval {
        let spans = meeting.segments.map { ($0.start, max($0.start, $0.end)) }.sorted { $0.0 < $1.0 }
        var total: TimeInterval = 0
        var current: (TimeInterval, TimeInterval)?
        for span in spans {
            if let open = current, span.0 <= open.1 {
                current = (open.0, max(open.1, span.1))
            } else {
                if let open = current { total += open.1 - open.0 }
                current = span
            }
        }
        if let open = current { total += open.1 - open.0 }
        return total
    }

    public static func isShortCall(_ meeting: Meeting) -> Bool {
        speechSeconds(meeting) < minimumSpeechSeconds
    }

    /// Everyone an owner can be: who was in the call, who the project expected, the recorder, named voices and `extra`
    /// (the project's people, voice prints). Heard-only people are not on it: they are guesses.
    public static func knownPeople(_ meeting: Meeting, extra: [String]) -> [String] {
        let named = meeting.segments.compactMap { segment -> String? in
            if case .remote(let name?) = segment.speaker, !Meeting.isUnnamedSpeaker(name) { name } else { nil }
        }
        var seen = Set<String>()
        return (meeting.attendees + (meeting.expectedAttendees ?? []) + [meeting.selfName].compactMap { $0 } + named + extra)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(PersonName.key($0)).inserted }
    }

    /// The known spelling of `owner`: the same name ignoring case and accents, a unique first name, or a close
    /// misspelling ("Mipiotr" > "Piotr Kowalski"). Labels, "Unassigned" and unknown names stay as given.
    public static func snapOwner(_ owner: String, known: [String]) -> String {
        let owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty, !Summarizer.isUnknownSpeaker(owner), !SummaryHeadings.isUnassigned(owner), owner.lowercased() != "you" else { return owner }
        let key = PersonName.key(owner)
        if let exact = known.first(where: { PersonName.key($0) == key }) { return cleaned(exact) }
        // The model saw names as `Prompts.header` prints them (cleaned and capped by `UntrustedText.inline`); an owner
        // copied from there, with or without the "…", is that attendee. Two attendees that look the same there: ambiguous.
        let seen = Set(known.filter { name in
            let shown = UntrustedText.inline(name, limit: 100)
            return PersonName.key(shown) == key || (shown.hasSuffix("…") && PersonName.key(String(shown.dropLast())) == key)
        }.map(cleaned))
        if seen.count > 1 { return owner }
        if let seen = seen.first { return seen }
        let single = !key.contains(" ")
        let limit = key.count <= 4 ? 1 : key.count <= 9 ? 2 : 3
        var best: (distance: Int, names: Set<String>) = (Int.max, [])
        for name in known {
            let full = PersonName.key(name)
            var distances = [editDistance(key, full)]
            if single, let first = full.split(separator: " ").first, first.count < full.count { distances.append(editDistance(key, String(first))) }
            let distance = distances.min()!
            guard distance <= limit else { continue }
            if distance < best.distance { best = (distance, [name]) } else if distance == best.distance { best.names.insert(name) }
        }
        return best.names.count == 1 ? cleaned(best.names.first!) : owner
    }

    /// A known name as an owner: on one line, without bidi or zero-width characters (it lands in "- [ ] Owner: task"
    /// lines and the meeting tools), never capped.
    static func cleaned(_ name: String) -> String { UntrustedText.inline(name, limit: .max) }

    /// Who may own an action item: the call's attendees, its named speakers, the recorder and "You". Unnamed voices
    /// ("Speaker 3") and people only the project context mentions are not on it.
    public static func allowedOwners(_ meeting: Meeting) -> Set<String> {
        let named = meeting.segments.compactMap { segment -> String? in
            if case .remote(let name?) = segment.speaker, !Meeting.isUnnamedSpeaker(name) { name } else { nil }
        }
        let people = meeting.attendees + named + [meeting.selfName].compactMap { $0 } + ["You"]
        return Set((people + people.map(cleaned)).map(PersonName.key))
    }

    /// A word of the meeting as owners are compared: no accents, lowercased.
    private static func nameKey(_ word: Substring) -> String { PersonName.key(String(word)).lowercased() }

    /// The words of the transcript that can be a name: ones written with a capital letter, or in a script without
    /// capitals. "team" in the middle of a sentence is not one.
    static func nameWords(_ meeting: Meeting) -> Set<String> {
        var words = Set<String>()
        for segment in meeting.segments {
            for word in segment.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where word.first?.isLowercase == false {
                words.insert(nameKey(word))
            }
        }
        return words
    }

    /// `owner` was named in the call: one of its names is a word of the transcript, exactly, declined ("Marku" for
    /// Marek, "Annie" for Anna) or misheard by a letter ("Marcus" for Markus).
    static func isNamed(_ owner: String, in words: Set<String>) -> Bool {
        owner.split(whereSeparator: { !$0.isLetter }).map(nameKey).filter { $0.count >= 3 }.contains { name in
            if words.contains(name) { return true }
            guard name.count >= 4 else { return false }
            return words.contains { word in
                guard abs(word.count - name.count) <= 3 else { return false }
                if name.count >= 5, editDistance(word, name) <= 1 { return true }
                return word.commonPrefix(with: name).count >= max(3, name.count - 2)
            }
        }
    }

    /// The items to keep: none for a short call; owners normalised and snapped to known people; an owner who is
    /// neither in `allowedOwners` nor named in the call (`isNamed`) made "Unassigned", as are unnamed voices; unsure, empty and repeated items dropped (a repeat lends its deadline, quote and tickets to the kept item).
    public static func refine(_ items: [SummaryActionItem], meeting: Meeting, knownPeople extra: [String]) -> [SummaryActionItem] {
        guard !isShortCall(meeting) else { return [] }
        let known = knownPeople(meeting, extra: extra)
        let allowed = allowedOwners(meeting)
        // Read only when an owner is not someone from the call.
        var spoken: Set<String>?
        var result: [SummaryActionItem] = []
        for var item in items {
            item.action = StructuredSummary.unbulleted(item.action)
            guard !StructuredSummary.isNone(item.action) else { continue }
            if let confidence = item.confidence, confidence < minimumConfidence { continue }
            // "Mateusz" with the voice it was guessed for, also when the model wrote both into the owner.
            let who = GuessedName.resolve(name: item.owner, speaker: item.ownerSpeaker, meeting: meeting)
            let owner = who.name
            item.ownerSpeaker = who.speaker
            if StructuredSummary.isNone(owner) || SummaryHeadings.isUnassigned(owner) || Summarizer.isUnknownSpeaker(owner)
                || owner.range(of: #"^(?:others|inni)$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                item.owner = SummaryHeadings.englishUnassigned
                item.ownerSpeaker = nil
            } else {
                let snapped = snapOwner(owner, known: known)
                if allowed.contains(PersonName.key(snapped)) {
                    item.owner = snapped
                } else {
                    // Someone given a task by name owns it without being an attendee ("Markus, you write the help
                    // texts"); a name the call never said (one only the project context has) owns nothing.
                    if spoken == nil { spoken = nameWords(meeting) }
                    item.owner = isNamed(owner, in: spoken ?? []) || isNamed(snapped, in: spoken ?? []) ? snapped : SummaryHeadings.englishUnassigned
                    if item.owner == SummaryHeadings.englishUnassigned { item.ownerSpeaker = nil }
                }
            }
            item.action = Summarizer.droppingOwner(item.owner, from: item.action)
            item.deadline = item.deadline.map(StructuredSummary.clean).flatMap { StructuredSummary.isNone($0) || Summarizer.isNoDueDate($0) ? nil : $0 }
            item.deadlineDate = ActionItemDates.valid(item.deadlineDate, meetingStart: meeting.startedAt)
            item.sourceQuote = item.sourceQuote.map(StructuredSummary.clean).flatMap { $0.isEmpty ? nil : $0 }
            if let index = result.firstIndex(where: { PersonName.key($0.owner) == PersonName.key(item.owner) && $0.ownerSpeaker == item.ownerSpeaker
                && similarity($0.action, item.action) >= duplicateSimilarity }) {
                var kept = result[index]
                if kept.deadline == nil { kept.deadline = item.deadline }
                if kept.deadlineDate == nil { kept.deadlineDate = item.deadlineDate }
                if kept.sourceQuote == nil { kept.sourceQuote = item.sourceQuote }
                let tickets = ((kept.tickets ?? []) + (item.tickets ?? [])).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                if !tickets.isEmpty { kept.tickets = tickets }
                kept.confidence = [kept.confidence, item.confidence].compactMap { $0 }.max()
                result[index] = kept
            } else {
                result.append(item)
            }
        }
        return result
    }

    /// The summary with its action items list (under "## Action items" or that heading in the meeting's language)
    /// replaced by the empty-list line, "- None recorded" or `none` in the meeting's language (short calls,
    /// free-text summaries).
    public static func clearingActionItems(_ markdown: String, none: String = SummaryHeadings.englishNone) -> String {
        var lines = markdown.components(separatedBy: "\n")
        guard let heading = SummaryHeadings.actionItemsHeadingIndex(in: lines, none: none) else { return markdown }
        let end = lines[(heading + 1)...].firstIndex { $0.hasPrefix("## ") } ?? lines.endIndex
        lines.replaceSubrange((heading + 1)..<end, with: ["- \(none)"] + (end < lines.endIndex ? [""] : []))
        return lines.joined(separator: "\n")
    }

    /// Lowercased words without accents or punctuation.
    static func normalized(_ text: String) -> [String] {
        PersonName.key(text).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// 0-1: the better of word overlap and character edit distance on the normalised texts.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let left = normalized(a), right = normalized(b)
        guard !left.isEmpty || !right.isEmpty else { return 1 }
        let shared = Set(left).intersection(right).count
        let jaccard = Double(shared) / Double(Set(left).union(right).count)
        let joinedLeft = left.joined(separator: " "), joinedRight = right.joined(separator: " ")
        let longest = max(joinedLeft.count, joinedRight.count)
        let characters = longest == 0 ? 1 : 1 - Double(editDistance(joinedLeft, joinedRight)) / Double(longest)
        return max(jaccard, characters)
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}

/// A summary that failed (Claude Code missing, logged out, at its limit, timed out) and is tried again on its own,
/// until `maximumAttempts` have failed. Kept in meeting.json, so the retry survives a relaunch.
public struct SummaryPending: Codable, Equatable, Sendable, Hashable {
    /// Failed attempts after which nothing more is scheduled: the meeting keeps its error and waits for "Retry now".
    public static let maximumAttempts = 3
    /// Waits after the 1st and 2nd failure; the 3rd ends the automatic retries.
    public static let backoff: [TimeInterval] = [300, 900]
    /// Waits after failures that don't count (`countsTowardMaximum`): 5 minutes, 15, then every 30 for as long as it takes.
    public static let waitingBackoff: [TimeInterval] = [300, 900, 1800]

    public var reason: String
    public var attempts: Int
    public var nextAttempt: Date
    /// Failures in a row that didn't count as attempts (`countsTowardMaximum`); sets the next wait.
    public var waits: Int?

    public init(reason: String, attempts: Int, nextAttempt: Date, waits: Int? = nil) {
        self.reason = reason
        self.attempts = attempts
        self.nextAttempt = nextAttempt
        self.waits = waits
    }

    enum CodingKeys: String, CodingKey {
        case reason, attempts, nextAttempt, waits
        /// Written by every version that stops at `maximumAttempts`; a file without it is from before the limit.
        case retryLimit
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reason = try container.decode(String.self, forKey: .reason)
        attempts = try container.decode(Int.self, forKey: .attempts)
        nextAttempt = try container.decode(Date.self, forKey: .nextAttempt)
        waits = try? container.decodeIfPresent(Int.self, forKey: .waits)
        // Before the limit existed retries never stopped, so a count of 3 or more there doesn't mean "given up":
        // such a meeting starts its count afresh, once (the next save writes the limit).
        if !container.contains(.retryLimit), attempts >= Self.maximumAttempts { attempts = 0 }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reason, forKey: .reason)
        try container.encode(attempts, forKey: .attempts)
        try container.encode(nextAttempt, forKey: .nextAttempt)
        try container.encodeIfPresent(waits, forKey: .waits)
        try container.encode(Self.maximumAttempts, forKey: .retryLimit)
    }

    /// `maximumAttempts` have failed: nothing more is scheduled, and `nextAttempt` means nothing.
    public var isExhausted: Bool { attempts >= Self.maximumAttempts }

    /// The state after another failure: one more attempt counted and the next one further out, or exhausted once
    /// `maximumAttempts` have failed. With `counts` false (`countsTowardMaximum`) no attempt is counted: the meeting
    /// stays pending and is tried again after a `waitingBackoff` wait, however long the cause lasts.
    public static func failed(_ previous: SummaryPending?, reason: String, counts: Bool = true, now: Date = Date()) -> SummaryPending {
        guard counts else {
            let waits = (previous?.waits ?? 0) + 1
            return SummaryPending(reason: reason, attempts: previous?.attempts ?? 0,
                                  nextAttempt: now.addingTimeInterval(waitingBackoff[min(waits, waitingBackoff.count) - 1]), waits: waits)
        }
        let attempts = (previous?.attempts ?? 0) + 1
        let wait = attempts < maximumAttempts ? backoff[min(attempts, backoff.count) - 1] : 0
        return SummaryPending(reason: reason, attempts: attempts, nextAttempt: now.addingTimeInterval(wait))
    }

    /// False for failures that say nothing about the meeting and end on their own or by the user's hand: the usage
    /// limit, no login or none confirmed, no Claude Code or one that can't start. Counting them would use up every
    /// waiting meeting's attempts during one long limit. A login that can't be confirmed or a Claude Code that can't
    /// start does count once part of the summary was sent, because every retry sends that part again.
    public static func countsTowardMaximum(_ error: Error) -> Bool {
        switch error as? ClaudeSummarizerError {
        case .usageLimit, .notLoggedIn, .loginUnconfirmed, .notInstalled, .checkNotStarted, .launchFailed: false
        default: true
        }
    }

    /// Every failure is retried except a transcript with nothing to summarize, notes that won't condense, a prompt
    /// too long for the model, a model Claude Code can't use and a CLI too old for the call: those fail the same way
    /// until the user changes something. Summaries turned off aren't a failure and aren't retried.
    public static func isRetryable(_ error: Error) -> Bool {
        if error is ClaudeSummariesOff { return false }
        switch error as? SummarizerError {
        case .emptyTranscript, .notesWontShrink: return false
        case nil: break
        }
        switch error as? ClaudeSummarizerError {
        case .modelUnavailable, .outdated: return false
        case .failed(let message): return !ClaudeSummarizerError.isPromptTooLong(message)
        default: return true
        }
    }

    /// Failures the next meeting would hit too (the usage limit, no login or none confirmed, no Claude Code, a login
    /// check that can't start): the rest of a batch of retries waits instead of each failing in turn. Apart from
    /// `countsTowardMaximum`: something sent changes only the count, and a call that can't start after its check
    /// doesn't stop the batch.
    public static func stopsBatch(_ error: Error) -> Bool {
        switch error as? ClaudeSummarizerError {
        case .usageLimit, .notLoggedIn, .loginUnconfirmed, .notInstalled, .checkNotStarted: true
        case .afterSending(let error): stopsBatch(error)
        default: false
        }
    }

    /// The retry moved to `earliest` when it was due before it, without counting an attempt: a batch stopped before
    /// reaching this meeting.
    public func postponed(until earliest: Date) -> SummaryPending {
        var pending = self
        pending.nextAttempt = max(nextAttempt, earliest)
        return pending
    }

    /// Meetings whose retry is due, earliest first; never an exhausted one. At launch (`launch` true) every pending
    /// meeting is due at once.
    public static func due(_ meetings: [Meeting], now: Date = Date(), launch: Bool = false) -> [UUID] {
        meetings.compactMap { meeting in meeting.summaryPending.map { (meeting.id, $0) } }
            .filter { !$0.1.isExhausted && (launch || $0.1.nextAttempt <= now) }
            .sorted { $0.1.nextAttempt < $1.1.nextAttempt }
            .map(\.0)
    }
}

extension ActionItem {
    /// `new` with the items ticked in `old` ticked again: each done item marks the most similar open item in `new`
    /// (task text compared without the owner, who may have been renamed).
    public static func carryingDone(from old: String, into new: String, threshold: Double = 0.7) -> String {
        func task(_ text: String) -> String {
            let withoutOwner = text.firstMatch(of: /^[^:]{1,60}:\s+(.*)$/).map { String($0.1) } ?? text
            return withoutOwner.replacingOccurrences(of: #"\s*\([^()]*\)\s*$"#, with: "", options: .regularExpression)
        }
        var result = new
        var open = parse(new).filter { !$0.done }
        for done in parse(old) where done.done {
            let scored = open.map { (item: $0, score: ActionItemRules.similarity(task(done.text), task($0.text))) }
            guard let best = scored.max(by: { $0.score < $1.score }), best.score >= threshold else { continue }
            result = setting(best.item, done: true, in: result)
            open.removeAll { $0.line == best.item.line }
        }
        return result
    }
}

extension Meeting {
    /// Unnamed voices ("Speaker 2") that spoke in a meeting whose summary has an "Unassigned" action item, in order
    /// of first line; empty when every item has an owner or every voice has a name. Naming them lets the rewritten
    /// summary assign those items.
    public var unnamedSpeakersBlockingOwners: [String] {
        guard let summary else { return [] }
        // Saved items always say "Unassigned"; a summary without them is read for the label in a built-in language.
        let unassigned = summary.actionItems.map { items in items.contains { SummaryHeadings.isUnassigned($0.owner) } }
            ?? [SummaryHeadings.englishUnassigned, SummaryHeadings.polishUnassigned].contains { summary.markdown.contains($0 + ":") }
        guard unassigned else { return [] }
        var seen = Set<String>()
        return segments.compactMap { segment -> String? in
            guard case .remote(let label?) = segment.speaker, Meeting.isUnnamedSpeaker(label), seen.insert(label).inserted else { return nil }
            return label
        }
    }
}
