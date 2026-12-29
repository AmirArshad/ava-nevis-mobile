import AVCore
import Foundation

/// Keeps of a model's draft what the transcript bears out.
///
/// It is a filter, no proof: a sentence can quote real words and still say something wrong
/// about them. That is why the screen always says that details may be wrong.
struct DraftCheck {
    struct Checked: Hashable, Sendable {
        var overview: String
        var keyPoints: [SummaryItem] = []
        var outcomes: [SummaryItem] = []
        var nextSteps: [SummaryItem] = []
        var openQuestions: [SummaryItem] = []
    }

    private static let questionMarks: Set<Character> = ["?", "？", "؟", "\u{37E}"]

    let quoteMatch: Double
    /// The transcript was written with question marks. Without any, a question cannot be told.
    let hasQuestionMarks: Bool

    /// The one spoken, and the one the draft is written in.
    let language: String

    init(quoteMatch: Double, passages: [Passage], language: String) {
        self.quoteMatch = quoteMatch
        self.language = language
        hasQuestionMarks = passages.contains { Self.asks($0.text) }
    }

    private static func asks(_ text: String) -> Bool { text.contains(where: questionMarks.contains) }

    /// `nil` when nothing usable is left.
    func check(_ draft: PieceDraft, of piece: Piece) -> Checked? {
        let finder = QuoteFinder(piece)
        let source = piece.passages.map { "\($0.speaker ?? "") \($0.text)" }.joined(separator: " ")
        let words = Set(Words.of(source)), numbers = Numbers(in: source, language: language)

        /// The same words are one entry, however often they are quoted.
        func entries(_ drafts: [PieceDraft.Entry], _ isRight: (PieceDraft.Entry, String) -> Bool = { _, _ in true }) -> [(SummaryItem, QuoteFinder.Place)] {
            var quoted: Set<[String]> = []
            var said: Set<[String]> = []
            return drafts.compactMap { draft in
                let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, let place = finder.place(of: draft.quote), place.share >= quoteMatch,
                      numbers.cover("\(draft.title ?? ""). \(text)"),
                      isRight(draft, finder.text(of: place)),
                      quoted.insert(Words.of(draft.quote)).inserted, said.insert(Words.of(text)).inserted
                else { return nil }
                return (SummaryItem(
                    title: draft.title, text: text, owner: known(draft.owner, in: words), due: known(draft.due, in: words),
                    times: [finder.time(of: place)]
                ), place)
            }
        }

        let steps = entries(draft.nextSteps) { draft, _ in !Self.asks(draft.quote) }
        let outcomes = entries(draft.outcomes) { draft, _ in !Self.asks(draft.quote) }
            // What someone will do stands under the next steps only.
            .filter { outcome in !steps.contains { $0.1 == outcome.1 } }
        let questions = entries(draft.openQuestions) { _, passage in !hasQuestionMarks || Self.asks(passage) }
        let overview = Self.sentences(draft.overview).filter { numbers.cover($0) }.joined(separator: " ")
        guard !overview.isEmpty, !Self.deniesTranscript(overview) else { return nil }
        return Checked(
            overview: overview, keyPoints: entries(draft.keyPoints).map(\.0), outcomes: outcomes.map(\.0),
            nextSteps: steps.map(\.0), openQuestions: questions.map(\.0)
        )
    }

    /// A name or a day only when it was said.
    private func known(_ text: String?, in words: Set<String>) -> String? {
        let text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let own = Words.of(text)
        guard !own.isEmpty, own.count <= 6, !["unknown", "none", "null"].contains(own.joined(separator: " ")), Set(own).isSubset(of: words) else { return nil }
        return text
    }

    static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { part, _, _, _ in
            if let part = part?.trimmingCharacters(in: .whitespacesAndNewlines), !part.isEmpty { result.append(part) }
        }
        return result
    }

    /// Says that there is nothing to summarise, although there was. One or two sentences only:
    /// a longer overview can talk about somebody's missing transcript.
    static func deniesTranscript(_ overview: String) -> Bool {
        guard sentences(overview).count <= 2 else { return false }
        return overview.range(of: denial, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let denial = [
        #"\b(no|empty|missing) (transcript|content)\b"#,
        #"\btranscript (is|was|appears|seems)( to be)? (not|empty|missing|unavailable|incomplete)\b"#,
        #"\bkein(e|en)? (transkript|inhalt)\b"#, #"\btranskript (ist|war|wurde) (nicht|leer)\b"#,
        #"\baucune? (transcription|contenu)\b"#, #"\bno hay (ninguna )?transcripci[oó]n\b"#,
        #"\bnessun[ao]? (trascrizione|contenuto)\b"#, #"\bnenhuma transcri[cç][aã]o\b"#,
    ].map { "(\($0))" }.joined(separator: "|")
}
