import AVCore
import Foundation

/// Keeps of a model's draft what the transcript bears out.
///
/// It is a filter, no proof: a sentence can quote real words and still say something wrong
/// about them. That is why the screen always says that details may be wrong.
struct DraftCheck {
    struct Checked: Codable, Hashable, Sendable {
        var overview: String
        /// By the key of their part.
        var items: [String: [SummaryItem]] = [:]
    }

    private let form: PieceForm
    let quoteMatch: Double
    /// The transcript was written with question marks. Without any, a question cannot be told.
    let hasQuestionMarks: Bool

    /// The one spoken, and the one the draft is written in.
    let language: String

    init(format: SummaryFormat = .other, quoteMatch: Double, passages: [Passage], language: String) {
        self.init(
            format: format, quoteMatch: quoteMatch, hasQuestionMarks: passages.contains { QuestionMark.isIn($0.text, language) }, language: language
        )
    }

    init(format: SummaryFormat, quoteMatch: Double, hasQuestionMarks: Bool, language: String) {
        form = PieceForm(format)
        self.quoteMatch = quoteMatch
        self.hasQuestionMarks = hasQuestionMarks
        self.language = language
    }

    private func asks(_ text: String) -> Bool { QuestionMark.isIn(text, language) }

    /// `nil` when nothing usable is left.
    func check(_ draft: PieceDraft, of piece: Piece) -> Checked? {
        let finder = QuoteFinder(piece, language: language)
        let source = piece.passages.map { "\($0.speaker ?? "") \($0.text)" }.joined(separator: " ")
        let words = Set(Words.of(source)), numbers = Numbers(in: source, language: language), runs = Self.runs(source)

        /// The same words are one entry, however often they are quoted.
        func entries(_ list: PieceForm.List) -> [(item: SummaryItem, place: QuoteFinder.Place)] {
            var quoted: Set<[String]> = []
            var said: Set<[String]> = []
            return (draft.entries[list.part.key] ?? []).compactMap { draft in
                var title = draft.title, text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                var found = finder.place(of: draft.quote)
                if list.kind == .quotation {
                    guard let quotation = finder.quotation(draft.quote) else { return nil }
                    (text, found) = (quotation.text, quotation.place)
                } else if list.kind == .name {
                    found = found ?? finder.place(ofName: draft.quote)
                } else if list.mayLackDetail, Self.saysNothing(text), let words = title?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    (title, text) = (nil, words)
                }
                guard !text.isEmpty, let place = found, place.share >= quoteMatch,
                      list.kind == .detail ? isExact(text, words, numbers, runs) && numbers.cover(title ?? "") : numbers.cover("\(title ?? ""). \(text)"),
                      isRight(list.kind, draft, place, finder),
                      list.kind != .name || finder.says(title ?? ""),
                      // One sentence can have two amounts in it.
                      quoted.insert(Words.of(draft.quote)).inserted || list.kind == .detail,
                      said.insert(Words.of((list.kind == .detail ? title ?? "" : "") + " " + text)).inserted
                else { return nil }
                return (SummaryItem(
                    title: title, text: text, owner: known(draft.owner, in: words), due: known(draft.due, in: words),
                    note: note(draft.note, list.note, words, numbers, finder.speaker(of: place)), times: [finder.time(of: place)]
                ), place)
            }
        }

        let overview = Self.sentences(draft.overview).filter { numbers.cover($0) }.joined(separator: " ")
        guard !overview.isEmpty, !Self.deniesTranscript(overview) else { return nil }
        let found = form.lists.map { (list: $0, entries: entries($0)) }
        // What someone will do stands under the steps only.
        let steps = Set(found.filter { $0.list.kind == .step }.flatMap { $0.entries.map(\.place) })
        let answered = found.filter { $0.list.kind == .answer }.flatMap { $0.entries.map(\.place) }
        return Checked(overview: overview, items: found.reduce(into: [:]) { items, found in
            let kept = found.entries.filter { entry in
                switch found.list.kind {
                case .decision: !steps.contains(entry.place)
                // What was answered is not open. The answer stands there or in the next line.
                case .question: !answered.contains { (entry.place.first...entry.place.last + 1).contains($0.last) }
                default: true
                }
            }
            if !kept.isEmpty { items[found.list.part.key] = kept.map(\.item) }
        })
    }

    private func isRight(_ kind: PieceForm.Kind, _ draft: PieceDraft.Entry, _ place: QuoteFinder.Place, _ finder: QuoteFinder) -> Bool {
        /// Whether the sentences that the quote is from ask. A model can leave out the mark.
        let quoted = finder.match(draft.quote)?.sentences
        let asks = asks(draft.quote) || quoted.map { finder.sentences[$0].contains(where: self.asks) } ?? false
        /// Whether a statement stands right behind a question of the quote.
        func isReplied(before end: Int) -> Bool {
            quoted.map { $0.contains { $0 + 1 < end && self.asks(finder.sentences[$0]) && !self.asks(finder.sentences[$0 + 1]) } } ?? false
        }
        switch kind {
        case .point, .quotation, .detail, .name: return true
        // A question settles nothing.
        case .decision: return !asks
        // "Could you start? Yes, tomorrow."
        case .step: return !asks || isReplied(before: (quoted?.upperBound ?? 0) + 1)
        case .answer:
            guard hasQuestionMarks, let quoted else { return true }
            // A model likes to quote the question here. Then something has to follow.
            if asks { return isReplied(before: finder.sentences.count) }
            return finder.sentences[max(0, quoted.lowerBound - Self.longestAnswer)..<quoted.lowerBound].contains(where: self.asks)
        case .question:
            guard hasQuestionMarks else { return true }
            // General is as it was.
            if form.format == .other { return self.asks(finder.text(of: place)) }
            // Where answers have a list of their own, Apple's model told here what somebody had answered.
            return asks && (self.asks(draft.text) || !form.lists.contains { $0.kind == .answer })
        }
    }

    /// In sentences. What stands further from a question does not count as its answer.
    private static let longestAnswer = 8

    /// The number, day or name was said just so.
    private func isExact(_ value: String, _ words: Set<String>, _ numbers: Numbers, _ runs: [[String]]) -> Bool {
        guard !Self.saysNothing(value) else { return false }
        // "3.5" is not 35. "1,250" is 1250, and the numbers know.
        if Self.isWhole(Words.of(value).joined(), in: runs) { return !value.contains(/\d[.,:٫]\d/) || numbers.cover(value) }
        return Words.of(value).allSatisfy { word in
            if words.contains(word) || Self.isWhole(word, in: runs) { return true }
            // "Forty two" is written as 42, and "the fourteenth" as 14th. A code with letters is said as it is.
            return word.wholeMatch(of: /\d+(st|nd|rd|th)?/) != nil && numbers.cover(word)
        } && numbers.cover(value, whole: true)
    }

    /// The words between two commas or other marks. A long number can be said digit by digit: "7 7 4 0 1 9 2".
    private static func runs(_ text: String) -> [[String]] {
        // "3.5 mg" is neither 5 mg nor 35 mg: a number that nobody says stands where its mark was.
        text.replacing(/(\d)[.,:٫٬–](?=\d)/) { "\($0.output.1) \(mark) " }
            .split { ",;:!?؟،\n".contains($0) }.flatMap { $0.split(separator: ". ") }.map { Words.of(String($0)) }
    }

    private static let mark = String(repeating: "0", count: 30)

    /// Whether neighbouring words are together exactly this, and no digits before or after belong to it.
    private static func isWhole(_ value: String, in runs: [[String]]) -> Bool {
        func isNumber(_ word: String) -> Bool { word.allSatisfy(\.isNumber) }
        return runs.contains { run in
            run.indices.contains { start in
                var said = ""
                for end in start..<run.count {
                    said += run[end]
                    guard value.hasPrefix(said) else { return false }
                    if said == value {
                        return !(run[start].first?.isNumber == true && start > 0 && isNumber(run[start - 1]))
                            && !(isNumber(run[end]) && end + 1 < run.count && isNumber(run[end + 1]))
                    }
                }
                return false
            }
        }
    }

    /// The words a model was told to write for nothing, and those it takes instead.
    private static func saysNothing(_ text: String) -> Bool {
        let words = Words.of(text)
        return words.isEmpty || ["unknown", "none", "null"].contains(words.joined(separator: " "))
    }

    private func note(_ text: String?, _ fact: SummaryFormat.Fact?, _ words: Set<String>, _ numbers: Numbers, _ speaker: String?) -> String? {
        switch fact {
        case nil: nil
        // The transcript knows better than the model.
        case .speaker: speaker ?? known(text, in: words)
        // The model's own word for the kind of an entry. It was not said and claims nothing.
        case .theme, .kind:
            text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { !Self.saysNothing($0) && Words.of($0).count <= 4 && numbers.cover($0) ? $0 : nil }
        default: known(text, in: words)
        }
    }

    /// A name or a day only when it was said.
    private func known(_ text: String?, in words: Set<String>) -> String? {
        let text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let own = Words.of(text)
        guard !Self.saysNothing(text), own.count <= 6, Set(own).isSubset(of: words) else { return nil }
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
