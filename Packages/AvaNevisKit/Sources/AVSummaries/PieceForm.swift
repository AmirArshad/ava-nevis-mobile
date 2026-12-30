import AVCore
import Foundation

/// What a model is asked for about one piece of a transcript: the lists of a format, the names their entries have
/// in the answer, and the words that explain them.
///
/// Both kinds of model get their form from here, Apple's as a schema and the downloaded ones as words and a grammar.
/// The desktop's words for the parts are written for larger models. These are shorter, name what to leave out, and
/// ask for a quote with each entry. For General they are what this app has always asked.
struct PieceForm: Sendable {
    /// What has to be true of an entry before it is kept. See `DraftCheck`.
    enum Kind: Hashable, Sendable {
        /// The quote was said, and no number is new. This holds for the others too.
        case point
        /// It was settled: a question settles nothing, and what someone will do stands under the steps only.
        case decision
        case step
        /// It was asked.
        case question
        /// A question that got an answer.
        case answer
        /// Somebody's own words, and nothing else.
        case quotation
        /// A number, day or name that was said just so.
        case detail
        /// Something with a name, which can be a single word.
        case name
    }

    /// What a field of an entry becomes.
    enum Role: Hashable, Sendable { case quote, title, text, fact(SummaryFormat.Fact) }

    struct Field: Hashable, Sendable {
        let name: String
        let role: Role
        /// In lower case, without a full stop.
        let meaning: String
        /// Whether the words of a downloaded model's form explain it beside its list, and not once for all.
        var isExplained = true
    }

    struct List: Hashable, Sendable {
        let part: SummaryFormat.Part
        let name: String
        let kind: Kind
        /// How many entries one piece may give.
        let most: Int
        /// Of all pieces together. `nil`: what the tuning says.
        let keep: Int?
        let what: String
        /// When it stays empty.
        let empty: String
        let fields: [Field]

        /// The model may write "none" for what goes on about the entry.
        var mayLackDetail: Bool { fields.contains { $0.role == .text && $0.meaning.hasSuffix("or none") } }
        /// What the `note` of an entry is.
        var note: SummaryFormat.Fact? { part.facts.first { $0 != .owner && $0 != .due } }
    }

    let format: SummaryFormat
    let lists: [List]

    static let quote = "the words from the transcript that say it, copied exactly"
    static let overviewName = "summary"
    static let overview = "two or three sentences on what was said, with the facts that matter"

    init(_ format: SummaryFormat) {
        self.format = format
        lists = format.parts.map { part in
            // Every part of the table has its rule. A test looks.
            let rule = (format == .other ? Self.generalRules[part.key] : nil) ?? Self.rules[part.key]!
            return List(
                part: part, name: rule.name ?? Self.camelCase(part.key), kind: rule.kind, most: rule.most, keep: rule.keep,
                what: rule.what, empty: rule.empty, fields: Self.fields(of: part, rule, quote: format == .other ? Self.quote : Self.wholeQuote)
            )
        }
    }

    /// An answer in the names of the form, for each entry a text by the name of its field.
    func draft<Failure>(overview: String, entries: (List) throws(Failure) -> [[String: String]]) throws(Failure) -> PieceDraft {
        var draft = PieceDraft(overview: overview)
        for list in lists {
            draft.entries[list.part.key] = try entries(list).map { said in
                var entry = PieceDraft.Entry(quote: "", text: "")
                for field in list.fields {
                    let text = said[field.name] ?? ""
                    switch field.role {
                    case .quote: entry.quote = text
                    case .title: entry.title = text
                    case .text: entry.text = text
                    case .fact(.owner): entry.owner = text
                    case .fact(.due): entry.due = text
                    case .fact: entry.note = text
                    }
                }
                return entry
            }
        }
        return draft
    }

    private static func camelCase(_ key: String) -> String {
        let words = key.split(separator: "_")
        return words[0] + words.dropFirst().map(\.localizedCapitalized).joined()
    }

    /// For Apple's model outside General. With the other words it noted "order batteries" for a meeting, which nobody
    /// had said, and nearly every entry was dropped.
    private static let wholeQuote = "a sentence from the transcript that says it, copied word for word"

    private static func fields(of part: SummaryFormat.Part, _ rule: Rule, quote: String) -> [Field] {
        var fields: [Field] = []
        if rule.kind == .quotation {
            fields.append(Field(name: "words", role: .quote, meaning: rule.text ?? ""))
        } else {
            fields.append(Field(
                name: "quote", role: .quote, meaning: (rule.quote ?? quote) + ", at most 12 words", isExplained: rule.kind == .answer
            ))
            if let detail = part.detail {
                fields.append(Field(name: part.text.name, role: .title, meaning: rule.text ?? "a few words"))
                fields.append(Field(name: detail.name, role: .text, meaning: rule.detail ?? "one sentence on what was said"))
            } else {
                fields.append(Field(name: "text", role: .text, meaning: rule.text ?? "one sentence", isExplained: false))
            }
        }
        for fact in part.facts { fields.append(Field(name: fact.rawValue, role: .fact(fact), meaning: rule.facts[fact] ?? meaning(of: fact))) }
        return fields
    }

    private static func meaning(of fact: SummaryFormat.Fact) -> String {
        switch fact {
        case .owner: "name of the person who will do it, or Unknown"
        case .due: "the day or date that was said for it, or none"
        case .speaker: "name of the person who said it, or Unknown"
        case .party: "name of the person or company that promised it, or Unknown"
        case .theme: "one or two words for what it is about"
        case .kind: "one word for what it shows, such as strength or concern"
        }
    }

    // MARK: The parts

    private struct Rule: Sendable {
        var name: String?
        var kind = Kind.point
        var most: Int
        var keep: Int?
        var what: String
        var empty = ""
        var quote: String?
        var text: String?
        var detail: String?
        var facts: [SummaryFormat.Fact: String] = [:]
    }

    private static let willDo = "the sentence from the transcript in which someone says they will do it, copied word for word"
    private static let questions = Rule(
        kind: .question, most: 2, what: "only questions that were asked and got no answer, each written as a question", empty: "Empty if there are none."
    )
    private static let quotes = Rule(
        kind: .quotation, most: 2, keep: 6, what: "only sentences that are worth quoting", empty: "Empty if there are none.",
        text: "one sentence that a person said, copied word for word as it stands there"
    )

    private static let steps = Rule(
        kind: .step, most: 4, what: "only what someone said they will do", empty: "Empty if nobody did.", quote: willDo, text: "what will be done"
    )

    /// Word for word what this app asked before there were other formats.
    private static let generalRules: [String: Rule] = [
        "key_points": Rule(most: 4, keep: 12, what: "main points"),
        "outcomes_and_takeaways": Rule(name: "outcomes", kind: .decision, most: 3, what: "only what was decided or settled", empty: "Empty if nothing was."),
        "next_steps": Rule(
            kind: .step, most: 4, what: steps.what, empty: steps.empty,
            quote: "the words from the transcript in which someone says they will do it, copied exactly", text: steps.text
        ),
        "open_questions": Rule(kind: .question, most: 2, what: "only questions that were asked and got no answer", empty: "Empty if there are none."),
    ]

    /// By the key of the part. A part that several formats have means the same in all of them.
    private static let rules: [String: Rule] = [
        "next_steps": steps,
        "open_questions": questions,
        // Meeting
        "topics": Rule(most: 4, keep: 12, what: "main topics"),
        "decisions": Rule(
            kind: .decision, most: 3, what: "only what was decided or settled", empty: "Empty if nothing was.",
            facts: [.owner: "name of the person who decided it, or Unknown"]
        ),
        "action_items": steps,
        "risks": Rule(most: 2, what: "only dangers and problems that someone named", empty: "Empty if nobody did."),
        // Appointment
        "key_findings": Rule(most: 3, keep: 12, what: "what was found or noticed", detail: "one sentence on what was said about it, or none"),
        "advice_and_guidance": Rule(
            kind: .decision, most: 3, what: "only what the expert advised to do or not to do", empty: "Empty if nothing was.",
            text: "the advice, in one sentence", detail: "the reason that was given for it, or none"
        ),
        "instructions_or_prep": Rule(
            most: 4, what: "only how to take something, how to care for something, or how to prepare", empty: "Empty if nothing was said."
        ),
        "questions_to_follow_up": questions,
        // Call
        "call_details": Rule(
            kind: .detail, most: 6, keep: 12, what: "only reference numbers, dates, times and amounts", empty: "Empty if none was said.",
            text: "what it is, in a few words", detail: "the number, date or amount alone, exactly as it was said"
        ),
        "outcomes_and_commitments": Rule(kind: .decision, most: 3, what: "only what was agreed or promised", empty: "Empty if nothing was."),
        "unresolved_issues": Rule(most: 2, what: "only problems that were not solved", empty: "Empty if there are none."),
        // Interview
        "background_and_themes": Rule(most: 3, keep: 12, what: "main themes"),
        "key_qa": Rule(
            kind: .answer, most: 4, keep: 12, what: "only questions that were asked and answered", empty: "Empty if there are none.",
            quote: "words from the answer, not from the question, copied exactly", text: "the question", detail: "one sentence on what was answered"
        ),
        "notable_quotes": quotes,
        "signals_and_highlights": Rule(most: 2, what: "what stands out about the person who was asked, each in a sentence that says what they did or said"),
        "follow_up_questions": questions,
        // Lecture
        "core_concepts": Rule(most: 4, keep: 12, what: "main ideas and terms that were explained", text: "its name", detail: "one sentence on how it was explained"),
        "examples_and_cases": Rule(
            most: 3, what: "only examples that were told", empty: "Empty if there are none.", detail: "one sentence on what it shows, or none"
        ),
        "key_takeaways": Rule(most: 3, what: "what to remember"),
        "study_questions": Rule(most: 2, what: "only what the listeners were told to think about or to read", empty: "Empty if nothing was."),
        // Podcast
        "chapters_and_segments": Rule(most: 4, keep: 12, what: "main topics, in their order"),
        "key_insights": Rule(most: 3, what: "ideas and opinions that someone gave"),
        "references_mentioned": Rule(
            kind: .name, most: 3, what: "only books, films, tools, websites and places that were named", empty: "Empty if none was.",
            text: "its name, exactly as it was said", detail: "one sentence on what was said about it"
        ),
        // Video
        "sections": Rule(most: 2, keep: 12, what: "main sections, in their order"),
        "demos_or_steps": Rule(
            most: 7, keep: 24, what: "only steps that were shown or explained, in their order", empty: "Empty if there are none.",
            text: "what to do, in a few words", detail: "how to do it, in one sentence, or none"
        ),
        // Voice note
        "key_thoughts": Rule(most: 3, keep: 12, what: "main thoughts"),
        "ideas": Rule(most: 3, what: "only ideas for something new", empty: "Empty if there are none."),
        "reminders_and_todos": Rule(
            kind: .step, most: 4, what: "only what has to be done or must not be forgotten", empty: "Empty if nothing was said.",
            quote: "the sentence from the transcript in which the person says it has to be done, copied word for word", text: "what has to be done"
        ),
        // Brainstorm
        "problem_or_goal": Rule(most: 2, keep: 3, what: "the problem or the goal of the talk", empty: "Empty if nobody said it."),
        "ideas_explored": Rule(most: 5, keep: 16, what: "ideas that were proposed"),
        "standout_concepts": Rule(
            most: 2, what: "only ideas that someone called good or best", empty: "Empty if nobody did.", detail: "the reason that was given for it, or none"
        ),
        "tradeoffs_and_concerns": Rule(most: 3, what: "only costs, limits and worries that someone named", empty: "Empty if nobody did."),
        "next_experiments": Rule(
            kind: .step, most: 3, what: "only what someone said they will try or find out", empty: "Empty if nobody did.", quote: willDo, text: "what will be done"
        ),
        // Music
        "musical_ideas": Rule(most: 4, keep: 12, what: "ideas for how to play it", text: "the part of the piece, such as verse or bridge"),
        "lyrics_and_themes": Rule(
            most: 2, what: "only lines from the words of a song, and what the song is about", empty: "Empty if there are none.",
            text: "the words of the line themselves, exactly as they were said", detail: "one sentence on what was said about it, or none"
        ),
        "mix_and_arrangement": Rule(most: 3, what: "only what was said about instruments, sound and recording", empty: "Empty if nothing was."),
        "next_takes": Rule(
            kind: .step, most: 3, what: "only what someone said they will do or play next, and who", empty: "Empty if nobody did.", quote: willDo, text: "what will be done"
        ),
    ]

    // MARK: What the format is about

    private struct Talk: Sendable {
        /// With "a" before it.
        var noun: String
        var pick: String
        var tell: String
    }

    private var talk: Talk { Self.talks[format]! }
    /// "a recording"
    var noun: String { talk.noun }
    /// What the reader needs to know, and what to pass over.
    var pick: String { talk.pick }
    /// What the overview of a whole recording says.
    var tell: String { talk.tell }

    private static let general = Talk(
        noun: "a recording",
        pick: "what changes, what was decided, who does what, dates, amounts and names. Pass over small talk, stories, the weather, and remarks about the talk itself.",
        tell: "Say what changed, what was decided and who does what."
    )

    private static let talks: [SummaryFormat: Talk] = [
        .other: general,
        .meeting: Talk(noun: "a meeting", pick: general.pick, tell: general.tell),
        .appointment: Talk(
            noun: "an appointment",
            pick: "what was found, what was advised and why, how to prepare, doses, dates and names. What was advised against or ruled out is as important. Pass over small talk and remarks about the talk itself.",
            tell: "Say what was found, what was advised and what comes next."
        ),
        .call: Talk(
            noun: "a phone call",
            pick: "why they called, reference numbers, dates, amounts, who promised what, and what is still open. What could not be promised is no promise. Pass over greetings and small talk.",
            tell: "Say why they called, what was promised by whom, and what is still open."
        ),
        .interview: Talk(
            noun: "an interview",
            pick: "who was asked, what they answered, their opinions, and the facts of their life and work. Pass over greetings and thanks.",
            tell: "Say who was asked and what they answered."
        ),
        .lecture: Talk(
            noun: "a lecture",
            pick: "what was explained, how it was explained, the examples, and what the listeners are asked to do. When something is called wrong, say that it is wrong. Pass over greetings and jokes.",
            tell: "Say what was explained and what follows from it."
        ),
        .podcast: Talk(
            noun: "a podcast",
            pick: "the topics, who holds which opinion, facts and names, and what was recommended. Pass over greetings, jokes and announcements.",
            tell: "Say what was talked about and who holds which opinion."
        ),
        .video: Talk(
            noun: "a video",
            pick: "what is shown, the steps in their order, tools, numbers and warnings. Pass over greetings and thanks.",
            tell: "Say what is shown and what matters when doing it."
        ),
        .voiceNote: Talk(
            noun: "a voice note that a person made for themselves",
            pick: "what the person thinks, their ideas, and what they want to remember. A wish or a joke is no task. Pass over where they are and what they are doing meanwhile.",
            tell: "Say what the person thinks and what they want to remember."
        ),
        .brainstorm: Talk(
            noun: "a brainstorm",
            pick: "the problem, the ideas, what speaks for and against them, and what will be tried. An idea is no decision. Pass over small talk and jokes.",
            tell: "Say what the problem is, which ideas they liked and what will be tried."
        ),
        .music: Talk(
            noun: "a music session",
            pick: "ideas for the music, words of the songs, sound and instruments, and what will be played next. Never name a key, a chord or a tempo that nobody said. Pass over small talk and jokes.",
            tell: "Say which piece they work on, what they changed and what comes next."
        ),
    ]
}
