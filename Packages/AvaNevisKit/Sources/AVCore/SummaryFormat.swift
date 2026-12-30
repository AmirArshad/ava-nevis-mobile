import Foundation

/// What a summary is made of: one format for each tag, the desktop's `tag-templates-v1`.
///
/// The table is taken word for word from the desktop app (`backend/summaries/templates.py` at `4a0e2233`), so that
/// both apps save the same parts under the same names. A change there has to be made here too.
public enum SummaryFormat: String, CaseIterable, Hashable, Sendable {
    case meeting, appointment, call, interview, lecture, podcast, video
    case voiceNote = "voice-note"
    case brainstorm, music
    /// General. On the desktop it belongs to the tag "Other".
    case other

    /// What the files say beside the name of the format.
    public static let version = "tag-templates-v1"

    /// The one that goes with a tag. Without a tag, or with one this app does not know: General.
    public init(tag: String?) { self = tag.flatMap(SummaryFormat.init) ?? .other }

    /// Its parts, in the order they are shown and saved.
    public var parts: [Part] { content.parts }
    public func part(_ key: String) -> Part? { parts.first { $0.key == key } }
    /// What such a recording is called, for the instructions of a model.
    public var noun: String { content.noun }
    /// What the desktop tells its model to look for, and what to beware of.
    public var focus: String { content.focus }
    public var caution: String { content.caution }
    /// The desktop's page also names the parts for which nothing was found.
    public var showsEmptyParts: Bool { content.showsEmptyParts }

    /// One list of a summary, with the names its entries have in the file. An entry is an object: its words, what
    /// goes on about them, the facts, then `timestamp`, or `timestamps` for several.
    public struct Part: Hashable, Sendable {
        public let key: String
        /// The words of an entry. In a `SummaryItem` with a `detail` they are its title.
        public let text: Field
        /// In a `SummaryItem` this is its text.
        public let detail: Field?
        public let facts: [Fact]
        public let hasSeveralTimes: Bool

        init(key: String, text: Field, detail: Field? = nil, facts: [Fact] = [], hasSeveralTimes: Bool = false) {
            self.key = key
            self.text = text
            self.detail = detail
            self.facts = facts
            self.hasSeveralTimes = hasSeveralTimes
        }
    }

    public struct Field: Hashable, Sendable {
        /// Its name in the file.
        public let name: String
        /// What belongs there, for the instructions of a model.
        public let meaning: String

        init(_ name: String, _ meaning: String) {
            self.name = name
            self.meaning = meaning
        }
    }

    /// Who, when or what kind. In a `SummaryItem` the first two are `owner` and `due`, the others its `note`.
    public enum Fact: String, CaseIterable, Hashable, Sendable {
        case owner, due, speaker, party, theme, kind
    }

    private struct Content: Sendable {
        let noun, focus, caution: String
        let showsEmptyParts: Bool
        let parts: [Part]
    }

    private var content: Content { Self.contents[self]! }

    private static let contents: [SummaryFormat: Content] = [
        .meeting: Content(
            noun: "meeting",
            focus: "The transcript chunk below is the only meeting content. Summarize that speech.",
            caution: "Use only evidence from the transcript. If an owner is not explicit, use \"Unknown\".",
            showsEmptyParts: true,
            parts: [
                Part(key: "topics", text: Field("title", "topic"), detail: Field("summary", "what was discussed"), hasSeveralTimes: true),
                Part(key: "decisions", text: Field("decision", "decision made"), facts: [.owner]),
                Part(key: "action_items", text: Field("task", "task"), facts: [.owner, .due]),
                Part(key: "risks", text: Field("risk", "risk or blocker")),
                Part(key: "open_questions", text: Field("question", "question")),
            ]
        ),
        .appointment: Content(
            noun: "appointment",
            focus: "Capture findings, professional advice, preparation instructions, due dates, and follow-up questions strictly from the appointment transcript.",
            caution: "Use only evidence from the transcript. Leave optional arrays empty when nothing is mentioned.",
            showsEmptyParts: false,
            parts: [
                Part(key: "key_findings", text: Field("finding", "key finding or observation"), detail: Field("detail", "specific context")),
                Part(key: "advice_and_guidance", text: Field("guidance", "recommendation or guidance"), detail: Field("rationale", "reason explained")),
                Part(key: "next_steps", text: Field("step", "next step"), facts: [.due]),
                Part(key: "instructions_or_prep", text: Field("instruction", "preparation or care instruction")),
                Part(key: "questions_to_follow_up", text: Field("question", "follow-up question")),
            ]
        ),
        .call: Content(
            noun: "call",
            focus: "Capture exact reference numbers, ticket IDs, dates, prices/amounts, party commitments, next steps, and unresolved issues from the call transcript.",
            caution: "Use only evidence from the transcript. Never fabricate IDs, amounts, or dates. If a party or owner is unclear, use \"Unknown\".",
            showsEmptyParts: false,
            parts: [
                Part(key: "call_details", text: Field("item", "reference, ticket ID, date, or amount"), detail: Field("value", "exact detail spoken")),
                Part(key: "outcomes_and_commitments", text: Field("commitment", "agreed outcome or promise"), facts: [.party]),
                Part(key: "next_steps", text: Field("step", "follow-up step"), facts: [.owner, .due]),
                Part(key: "unresolved_issues", text: Field("issue", "open issue or blocker")),
            ]
        ),
        .interview: Content(
            noun: "interview",
            focus: "Summarize themes, key Q&A pairs, faithful notable quotes, signals/highlights, and follow-up questions strictly from the interview transcript.",
            caution: "Use only evidence from the transcript. Do not fabricate quotes. If a speaker is not explicit, use \"Unknown\".",
            showsEmptyParts: false,
            parts: [
                Part(key: "background_and_themes", text: Field("theme", "recurring theme"), detail: Field("summary", "context covered"), hasSeveralTimes: true),
                Part(key: "key_qa", text: Field("question", "question asked"), detail: Field("answer_summary", "concise summary of the answer")),
                Part(key: "notable_quotes", text: Field("quote", "direct or faithful quote"), facts: [.speaker]),
                Part(key: "signals_and_highlights", text: Field("point", "notable signal, strength, or concern"), facts: [.kind]),
                Part(key: "follow_up_questions", text: Field("question", "open follow-up question")),
            ]
        ),
        .lecture: Content(
            noun: "lecture",
            focus: "Organize core concepts, examples or case studies, key takeaways, and study/review questions grounded in the lecture transcript.",
            caution: "Use only evidence from the transcript. Do not invent outside definitions not stated by the speaker.",
            showsEmptyParts: false,
            parts: [
                Part(key: "core_concepts", text: Field("concept", "concept or theorem"), detail: Field("explanation", "how it was explained"), hasSeveralTimes: true),
                Part(key: "examples_and_cases", text: Field("example", "example or case study"), detail: Field("takeaway", "what it illustrates")),
                Part(key: "key_takeaways", text: Field("takeaway", "main takeaway")),
                Part(key: "study_questions", text: Field("question", "question or topic to review")),
            ]
        ),
        .podcast: Content(
            noun: "podcast",
            focus: "Capture discussion chapters/segments, key insights, notable quotes, and books/tools/references mentioned in the podcast transcript.",
            caution: "Use only evidence from the transcript. If a speaker is not explicit, use \"Unknown\".",
            showsEmptyParts: false,
            parts: [
                Part(key: "chapters_and_segments", text: Field("title", "segment title"), detail: Field("summary", "what was discussed"), hasSeveralTimes: true),
                Part(key: "key_insights", text: Field("insight", "key idea or argument"), facts: [.speaker]),
                Part(key: "notable_quotes", text: Field("quote", "memorable quote"), facts: [.speaker]),
                Part(key: "references_mentioned", text: Field("name", "book, tool, paper, or guest"), detail: Field("context", "how it was referenced")),
            ]
        ),
        .video: Content(
            noun: "video",
            focus: "Capture video sections, key takeaways, concrete walkthrough/demo steps, and references mentioned in the transcript.",
            caution: "Use only evidence from the transcript. Leave optional arrays empty when not present.",
            showsEmptyParts: false,
            parts: [
                Part(key: "sections", text: Field("title", "section title"), detail: Field("summary", "what was covered"), hasSeveralTimes: true),
                Part(key: "key_takeaways", text: Field("takeaway", "main takeaway")),
                Part(key: "demos_or_steps", text: Field("step", "walkthrough step or demo"), detail: Field("detail", "specific commands or actions")),
                Part(key: "references_mentioned", text: Field("name", "resource, library, or link mentioned"), detail: Field("context", "how it was used")),
            ]
        ),
        .voiceNote: Content(
            noun: "voice note",
            focus: "Clean up spoken thoughts, ideas, explicit reminders/to-dos, and open questions without inventing formal corporate action items not spoken.",
            caution: "Use only evidence from the transcript. Never turn casual musings into invented formal tasks.",
            showsEmptyParts: false,
            parts: [
                Part(key: "key_thoughts", text: Field("thought", "core thought"), detail: Field("detail", "supporting reflection")),
                Part(key: "ideas", text: Field("idea", "captured idea")),
                Part(key: "reminders_and_todos", text: Field("task", "explicit reminder or to-do"), facts: [.due]),
                Part(key: "open_questions", text: Field("question", "open question to revisit")),
            ]
        ),
        .brainstorm: Content(
            noun: "brainstorm",
            focus: "Capture the problem or goal, ideas explored, standout concepts, tradeoffs/concerns, and next experiments from the brainstorm transcript.",
            caution: "Use only evidence from the transcript. If an owner is not explicit, use \"Unknown\".",
            showsEmptyParts: false,
            parts: [
                Part(key: "problem_or_goal", text: Field("statement", "problem statement or goal")),
                Part(key: "ideas_explored", text: Field("idea", "idea pitched"), facts: [.theme]),
                Part(key: "standout_concepts", text: Field("concept", "promising concept"), detail: Field("why", "why it stood out")),
                Part(key: "tradeoffs_and_concerns", text: Field("concern", "tradeoff, constraint, or concern")),
                Part(key: "next_experiments", text: Field("experiment", "next prototype or test"), facts: [.owner]),
            ]
        ),
        .music: Content(
            noun: "music session",
            focus: "Capture only musical ideas, spoken lyrics/themes, mix/arrangement notes, and next takes explicitly stated in the transcript. NEVER invent lyrics, chords, keys, or BPM not explicitly spoken.",
            caution: "Use only evidence explicitly spoken in the transcript. NEVER invent lyrics, chords, or melodies not present in the transcript.",
            showsEmptyParts: false,
            parts: [
                Part(key: "musical_ideas", text: Field("section", "verse, chorus, bridge, or groove"), detail: Field("notes", "musical idea discussed")),
                Part(key: "lyrics_and_themes", text: Field("line_or_theme", "spoken lyric or theme"), detail: Field("notes", "context discussed")),
                Part(key: "mix_and_arrangement", text: Field("note", "arrangement, instrumentation, or mix note")),
                Part(key: "next_takes", text: Field("task", "next take or rehearsal task")),
            ]
        ),
        .other: Content(
            noun: "recording",
            focus: "The transcript chunk below is the only recording content. Summarize the key points, outcomes/takeaways, next steps, and open questions.",
            caution: "Use only evidence from the transcript. If an owner is not explicit, use \"Unknown\".",
            showsEmptyParts: false,
            parts: [
                Part(key: "key_points", text: Field("title", "key point"), detail: Field("summary", "what was covered"), hasSeveralTimes: true),
                Part(key: "outcomes_and_takeaways", text: Field("takeaway", "outcome or takeaway")),
                Part(key: "next_steps", text: Field("step", "next step"), facts: [.owner, .due]),
                Part(key: "open_questions", text: Field("question", "open question")),
            ]
        ),
    ]
}
