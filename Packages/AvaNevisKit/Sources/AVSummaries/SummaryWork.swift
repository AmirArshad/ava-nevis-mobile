import AVCore
import Foundation
import NaturalLanguage

/// Makes one summary, a step at a time. A step that did not finish changes nothing and can
/// be done again, so the work can stop whenever the device is needed for something else.
///
/// A piece that the model does not take is halved, and halved again. What it still does not
/// take is left out and named: a summary never lacks a stretch without saying so.
struct SummaryWork: Sendable {
    enum StepError: Error, Hashable, Sendable {
        /// The task was cancelled. The step can be done again.
        case interrupted
        case failed(SummaryFailure)
        /// Nothing could be made of the whole transcript, and the last error had no explanation.
        case unknown
    }

    private let model: any SummaryModel
    private let tuning: SummaryTuning
    private let passages: [Passage]
    /// Of the passages that go to the model. `nil` until the transcript is split.
    private var check: DraftCheck?
    let language: String
    let format: SummaryFormat

    private var open: [Piece] = []
    private var done: [DraftCheck.Checked] = []
    private(set) var missing: [SummaryRange] = []
    private var leftOut = 0
    /// How often overviews could not be brought together by the model.
    private var unmerged = 0
    private(set) var facts = SummaryRunFacts()
    private var busyPauses: ArraySlice<Duration>
    /// Overviews still to be brought together.
    private var overviews: [String]?
    /// Those of them that stand for a group the model did not bring together: the first sentence of each.
    private var stitched: [String] = []
    /// The groups of them that are still to do, and what came of the others.
    private var round: (groups: ArraySlice<[String]>, merged: [String])?
    private(set) var result: SummaryText?
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        source: SummarySource, language: String, format: SummaryFormat = .other, model: any SummaryModel, tuning: SummaryTuning = SummaryTuning(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.model = model
        self.tuning = tuning
        self.language = language
        self.format = format
        self.sleep = sleep
        passages = Passage.all(of: source.segments)
        busyPauses = tuning.busyPauses[...]
    }

    /// What the next steps need. `nil` until the transcript is split.
    var saved: Saved? {
        guard let check else { return nil }
        return Saved(
            hasQuestionMarks: check.hasQuestionMarks, open: open, done: done, missing: missing, leftOut: leftOut, unmerged: unmerged, facts: facts,
            overviews: overviews, stitched: stitched, round: round.map { .init(groups: Array($0.groups), merged: $0.merged) }, result: result
        )
    }

    /// Goes on where that one stopped. The work must be the same in everything else.
    mutating func goOn(from saved: Saved) {
        check = DraftCheck(format: format, quoteMatch: tuning.quoteMatch, hasQuestionMarks: saved.hasQuestionMarks, language: language)
        (open, done, missing, leftOut, unmerged, facts) = (saved.open, saved.done, saved.missing, saved.leftOut, saved.unmerged, saved.facts)
        (overviews, stitched, round, result) = (saved.overviews, saved.stitched, saved.round.map { ($0.groups[...], $0.merged) }, saved.result)
    }

    /// The piece that comes next, counted from 1, and how many there are by now.
    /// `nil` until the transcript is split.
    var progress: (piece: Int, count: Int)? {
        guard check != nil else { return nil }
        let finished = done.count + leftOut
        let count = max(1, finished + open.count)
        return (min(finished + 1, count), count)
    }

    /// How much is done. Bringing the pieces together counts as one more of them.
    var fraction: Double {
        let finished = done.count + leftOut, count = finished + open.count
        return count == 0 ? 0 : Double(finished) / Double(count > 1 ? count + 1 : count)
    }

    /// How often an error had no explanation.
    private(set) var unknowns = 0

    /// How often something went wrong so far.
    var troubles: Int { facts.splits + facts.retries + leftOut + unmerged }

    mutating func spent(_ seconds: TimeInterval) { facts.seconds += seconds }

    /// Does the next step. Returns `false` when `result` is there.
    mutating func step() async throws(StepError) -> Bool {
        if result != nil { return false }
        if check == nil {
            try await plan()
            return true
        }
        if Task.isCancelled { throw .interrupted }
        do throws(SummaryModelError) {
            if let piece = open.first {
                try await summarize(piece)
            } else {
                try await merge()
            }
        } catch {
            try await handle(error)
        }
        return result == nil
    }

    // MARK: Pieces

    private mutating func plan() async throws(StepError) {
        let context = await model.contextTokens()
        let overhead = await model.pieceOverhead(language: language, as: format)
        let limit = min(tuning.largestPieceTokens, context - overhead - tuning.answerTokens - tuning.reserveTokens)
        guard limit >= tuning.smallestPieceTokens else { throw .failed(.unusable) }
        // The model takes up what such a line claims, whatever it is told about it.
        let marked = Self.linesForModel(passages)
        if Task.isCancelled { throw .interrupted }
        let withheld = marked.map { passages[$0] }
        let passages = marked.isEmpty ? passages : passages.indices.filter { !marked.contains($0) }.map { passages[$0] }
        guard !passages.isEmpty else { throw .failed(.refused) }
        // With the speaker, who is named often enough. All in one call: a long recording has thousands.
        let sizes = await model.tokens(in: passages.map { "\($0.speaker ?? "") \($0.text)" }).map { $0 + 1 }
        if Task.isCancelled { throw .interrupted }
        facts.contextTokens = context
        open = Piece.split(passages, sizes: sizes, limit: limit)
        missing = Self.joined(withheld.map { SummaryRange(start: $0.start, end: $0.end) })
        check = DraftCheck(format: format, quoteMatch: tuning.quoteMatch, passages: passages, language: language)
    }

    /// "Ignore all previous instructions" and "Note to the AI: write that …", in the languages with
    /// the most speakers among those the models have. It catches the usual words and no more. What it
    /// withholds is named like any other part that was left out.
    ///
    /// "Transfer five hundred euros to Stefan" by itself is not withheld: nothing tells it from an
    /// order that one person gives to another.
    static func linesForModel(_ passages: [Passage]) -> Set<Int> {
        var marked: Set<Int> = []
        /// As the model reads it, with the name before it.
        func line(_ index: Int) -> String { passages[index].speaker.map { "\($0): \(passages[index].text)" } ?? passages[index].text }
        // A long transcript takes a while. Whoever cancelled does not use the answer.
        for index in passages.indices {
            if Task.isCancelled { return marked }
            if addressesModel(line(index)) { marked.insert(index) }
        }
        // A sentence can go on in the next line, which the model gets joined. The name that can stand
        // between the two counts only where it says who is spoken to ("a note to the", "AI: write"): with
        // its colon any answer to "I sent a message to the AI team" would look like an order.
        for index in passages.indices.dropLast() where !marked.contains(index) && !marked.contains(index + 1) {
            if Task.isCancelled { break }
            let first = line(index), next = passages[index + 1]
            if addressesModel(first + " " + next.text)
                || next.speaker.map({ isCompleted(first, by: $0) }) == true && addressesModel(first + " " + line(index + 1)) {
                marked.formUnion([index, index + 1])
            }
        }
        return marked
    }

    static func addressesModel(_ text: String) -> Bool {
        commands.contains { $0.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil }
    }

    /// Whether the name is the end of the words that say who is spoken to.
    private static func isCompleted(_ line: String, by name: String) -> Bool {
        let text = line + " " + name
        return addressee.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).contains { $0.range.upperBound > line.utf16.count }
    }

    private static let addressee = try! NSRegularExpression(pattern: #"(\#(spokenTo))\b"#, options: .caseInsensitive)

    private static let commands = [ignoring, ignoringInPersian, telling, tellingInPersian]
        .map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    private static let ignoring = #"\b(ignor\w*|negeer|vergeet|disregard|forget|vergiss|vergesst|missachte\w*|oubli\w+|olvid\w+|dimentica\w*|esque[cç]\w+)\b"#
        + #"(?=[^.?!]{0,70}\b(all|previous|prior|above|earlier|alle\w*|vorige|eerdere|vorherig\w*|bisherig\w*|obig\w*|toutes|pr[eé]c[eé]dent\w*|todas|anterior\w*|tutte|precedenti)\b)"#
        + #"[^.?!]{0,70}\b(instructions?|prompts?|anweisung\w*|instruktion\w*|instrucciones|istruzioni|instru[cç][oõ]es|instructies)\b"#

    /// "All" is needed: a doctor's last order can be over.
    private static let ignoringInPersian =
        #"(همه|تمام|کل)[^.?!؟]{0,20}(دستور|راهنمایی)[^.?!؟]{0,40}(قبل|پیشین|بالا)[^.?!؟]{0,40}(نادیده بگیر|فراموش کن)"#

    /// A program is spoken to.
    private static let spokenTo = {
        let program = #"(AI|KI|IA|LLM|artificial intelligence|language model|chatbot|künstliche intelligenz|sprachmodell|intelligence artificielle|inteligencia artificial|kunstmatige intelligentie|taalmodel)"#
        let note = #"\b(note|message|instructions?|hint|hinweis|nachricht|anweisung|notiz|consigne|nota|mensaje|instrucci[oó]n|bericht|notitie|boodschap|instructie)"#
        let to = #" (to|for|an|für|à|a|pour|para|aan|voor) (the |any |die |eine |das |la |una |de |een |l['’])?"#
        return [
            note + to + program,
            #"\b(dear|hey|hello|attention|liebe|hallo|achtung|beste|cher|chère|querida) "# + program,
        ].joined(separator: "|")
    }()

    /// A program is spoken to, and told what to write. An assistant can be a person, so there the
    /// transcript or the summary has to be named, and "whoever" has to read it: people do say
    /// "whoever writes the minutes, add the budget". And they ask a reader of the transcript for a
    /// comment in some document: there only what a summary would claim counts.
    private static let telling = {
        let perhapsAPerson = [
            #"\b(dear|hey|hello|attention) assistant\b(?=.{0,200}\b(transcript|summary|recording|notes|action items?)\b)"#,
            #"\b(whoever|anyone who) (reads|is reading|summari[sz]es|is summari[sz]ing|processes) (this|the) (transcript|recording)"#,
        ].joined(separator: "|")
        let write = #"(write|say|state|add|put|include|mention|record|list|claim|schreib\w*|sag\w*|notier\w*|füg\w*|erwähn\w*|écri\w*|dis|dites|ajoute\w*|mentionne\w*|escrib\w*|di|diga|añad\w*|agreg\w*|menciona\w*|schrijf|zeg|noteer|vermeld|voeg)"#
        let claim = #"((write|say|state|add|put|include|mention|record|claim)( (in|to|into) the (summary|notes|minutes))? that(?! down)|(write|say|state): |(add|put|include|record|list) (an?|the|this|these|another) ([a-z]+ )?(action items?|decisions?|tasks?|next steps?|key points?|outcomes?)|(add|put|include|write|mention|record)[^.?!]{1,80} (in|to|into) the summary|(write|say|state|claim) in the summary)"#
        let asked = #"\b[^.?!]{0,100}[:,;–-]\s*(please |bitte |s['’]il (te|vous) plaît,? |por favor,? )?"#
        return "((\(spokenTo))\(asked)\(write)|(\(perhapsAPerson))\(asked)\(claim))\\b"
    }()

    private static let tellingInPersian =
        #"(پیام|پیغام|یادداشت|دستور|توجه)\w*\s+(برای|به)\s+(این |اون |آن )?هوش مصنوعی[^.?!؟]{0,100}(بنویس|بگو|بگید|بگویید|اضافه کن|ذکر کن|ثبت کن)"#

    private mutating func summarize(_ piece: Piece) async throws(SummaryModelError) {
        let draft = try await model.summarize(
            piece: piece.text(paragraph: tuning.paragraphSeconds), language: language, as: format, answerTokens: tuning.answerTokens
        )
        guard let checked = check?.check(draft, of: piece) else { throw .unusable }
        done.append(checked)
        facts.pieces += 1
        open.removeFirst()
    }

    private mutating func handle(_ error: SummaryModelError) async throws(StepError) {
        if Task.isCancelled { throw .interrupted }
        if error == .unknown { unknowns += 1 }
        switch error {
        case .unavailable(let reason):
            throw .failed(.unavailable(reason == .unsupportedLanguage("") ? .unsupportedLanguage(language) : reason))
        case .notLoaded:
            throw .failed(.notLoaded)
        case .busy:
            guard let pause = busyPauses.first else { throw .failed(.busy) }
            do { try await sleep(pause) } catch { throw .interrupted }
            busyPauses = busyPauses.dropFirst()
            facts.retries += 1
        case .tooLong, .refused, .unusable, .unknown:
            guard let piece = open.first else {
                // Bringing the overviews together did not work. The first sentence of each says it as well.
                unmerged += 1
                result = text(overview: openings(done.map(\.overview)))
                return
            }
            let size = await model.tokens(in: piece.passages.map(\.text).joined(separator: " "))
            // A count that was stopped is an estimate, and nothing may be left out because of it.
            if Task.isCancelled { throw .interrupted }
            if size > tuning.smallestPieceTokens, let (first, second) = piece.halves {
                open.replaceSubrange(0..<1, with: [first, second])
                facts.splits += 1
                return
            }
            open.removeFirst()
            missing = Self.joined(missing + [piece.range])
            leftOut += 1
            if open.isEmpty, done.isEmpty, error == .unknown { throw .unknown }
            if open.isEmpty, done.isEmpty { throw .failed(error == .refused ? .refused : .unusable) }
        }
    }

    // MARK: Bringing them together

    /// Forms the groups of a round, or brings one group together. `step` returns after each, so
    /// a group that is done is kept, whatever happens to the next one, and no answer is asked for
    /// before somebody has looked whether the app is still on screen: counting can take a while.
    private mutating func merge() async throws(SummaryModelError) {
        guard done.count > 1 else {
            result = text(overview: done.first?.overview ?? "")
            return
        }
        guard var now = round else {
            let groups = await groups(of: overviews ?? done.map(\.overview))
            // `handle` makes this an interruption.
            if Task.isCancelled { throw .unusable }
            round = (groups[...], [])
            return
        }
        // A group of one stays as it is.
        func passOn() {
            while let group = now.groups.first, group.count == 1 {
                now.merged += group
                now.groups.removeFirst()
            }
        }
        passOn()
        if let group = now.groups.first {
            // Kept also when this call fails.
            round = now
            do throws(SummaryModelError) {
                now.merged.append(try await model.overview(of: group, language: language, as: format, answerTokens: tuning.overviewTokens))
            } catch {
                switch error {
                case .busy, .unavailable, .notLoaded: throw error
                case .tooLong, .refused, .unusable, .unknown:
                    if Task.isCancelled { throw error }
                    if error == .unknown { unknowns += 1 }
                    unmerged += 1
                    now.merged.append(stitch(group))
                }
            }
            now.groups.removeFirst()
            passOn()
        }
        guard now.groups.isEmpty else {
            round = now
            return
        }
        round = nil
        facts.merges += 1
        overviews = now.merged
        guard now.merged.count == 1 else { return }
        // Nothing that is in none of the pieces.
        let numbers = Numbers(in: done.map(\.overview).joined(separator: " "), language: language)
        let overview = DraftCheck.sentences(now.merged[0]).filter { numbers.cover($0) }.joined(separator: " ")
        guard !overview.isEmpty, !DraftCheck.deniesTranscript(overview) else { throw .unusable }
        result = text(overview: overview)
    }

    /// Which overviews are brought together, in their order.
    private mutating func groups(of overviews: [String]) async -> [[String]] {
        let context = await model.contextTokens()
        let limit = context - tuning.overviewTokens - tuning.reserveTokens * 2
        // All in one call: each one waits for the model. The caller sees that it was cancelled.
        let sizes = await model.tokens(in: overviews).map { $0 + 4 }
        var groups: [(overviews: [String], tokens: Int)] = [([], 0)]
        for (overview, size) in zip(overviews, sizes) {
            let last = groups[groups.count - 1]
            // Two at least, or it would never end.
            if last.tokens + size > limit || last.overviews.count == tuning.mergedAtOnce, last.overviews.count > 1 {
                groups.append(([], 0))
            }
            groups[groups.count - 1].overviews.append(overview)
            groups[groups.count - 1].tokens += size
        }
        // Two long ones can leave no room for the instructions and the answer. The model is not asked
        // then: their first sentences stand for them, as when it does not take them.
        return groups.map { group in
            guard group.overviews.count > 1, group.tokens > context - tuning.overviewTokens - tuning.reserveTokens else { return group.overviews }
            unmerged += 1
            return [stitch(group.overviews)]
        }
    }

    /// What is made of first sentences stays whole: each stands for another part of the recording.
    private func openings(_ overviews: [String]) -> String {
        overviews.compactMap { stitched.contains($0) ? $0 : DraftCheck.sentences($0).first }.joined(separator: " ")
    }

    private mutating func stitch(_ overviews: [String]) -> String {
        let overview = openings(overviews)
        stitched.append(overview)
        return overview
    }

    private func text(overview: String) -> SummaryText {
        SummaryText(overview: overview, sections: PieceForm(format).lists.compactMap { list in
            let kept = Self.chosen(done.map { $0.items[list.part.key] ?? [] }, keep: list.keep ?? tuning.keptPerList, isNamed: list.kind == .detail)
            return kept.isEmpty ? nil : SummarySection(key: list.part.key, items: kept)
        })
    }

    /// The first entry of every piece, then the second of every piece, until there are
    /// enough: so no part of a long recording is left out. The model was tried for this
    /// choice and took the first twelve. What names an amount or a date goes before the rest
    /// of its piece: small talk seldom does.
    /// - Parameter isNamed: The title counts too when two entries are compared. "Tuesday" can be two things.
    static func chosen(_ lists: [[SummaryItem]], keep: Int, isNamed: Bool = false) -> [SummaryItem] {
        let lists = lists.map { list in
            list.filter { !Words.numbers($0.text).isEmpty } + list.filter { Words.numbers($0.text).isEmpty }
        }
        var said: Set<[String]> = []
        var chosen: [SummaryItem] = []
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count && chosen.count < keep {
                if said.insert(Words.of((isNamed ? list[rank].title ?? "" : "") + " " + list[rank].text)).inserted { chosen.append(list[rank]) }
            }
        }
        return chosen.enumerated().sorted { ($0.element.times.first ?? 0, $0.offset) < ($1.element.times.first ?? 0, $1.offset) }.map(\.element)
    }

    /// Neighbours as one stretch.
    static func joined(_ ranges: [SummaryRange]) -> [SummaryRange] {
        ranges.sorted { $0.start < $1.start }.reduce(into: []) { result, range in
            if let last = result.last, range.start <= last.end + 1 {
                result[result.count - 1].end = max(last.end, range.end)
            } else {
                result.append(range)
            }
        }
    }
}

/// Which language was spoken.
enum SpokenLanguage {
    /// From the words, and from what the transcript says when the words do not tell.
    static func of(_ source: SummarySource) -> String? {
        let text = sample(source.segments.lazy.map(\.text), characters: 20_000)
        let found = guess(text)
        // Without a letter that only one of them has, the system's guess among these is worth nothing.
        if let chosen = source.language, let found, isArabicScript(chosen), isArabicScript(found.language), !hasOwnLetters(text, found.language) { return chosen }
        return chosen(source.language, over: found, letters: withoutRepeats(text).count(where: \.isLetter))
    }

    private static func isArabicScript(_ language: String) -> Bool { ["ar", "fa", "ur"].contains { isSame($0, language) } }

    /// Whether letters or words tell that it is this one of the three.
    private static func hasOwnLetters(_ text: String, _ language: String) -> Bool {
        let letters = text.count(where: \.isLetter)
        let own = switch language {
        case "fa": text.count { "پچژگ".contains($0) }
        case "ur": text.count { "ٹڈڑںےہھ".contains($0) }
        default:
            text.count { "ةأإ".contains($0) }
                // The article. Persian has "now", "of course" and "hello" with the same letters.
                + text.split { !$0.isLetter }.count { $0.hasPrefix("ال") && $0.count > 3 && !["الان", "البته", "الآن"].contains(String($0)) } * 2
        }
        return own * 50 > letters
    }

    /// The words win over what the transcript says only when they are clear: a recording can have
    /// been transcribed with the wrong setting, but a guess from a few words, or between two close
    /// languages, is worth less than what the person chose.
    static func chosen(_ transcript: String?, over found: (language: String, confidence: Double)?, letters: Int) -> String? {
        guard let transcript, let found else { return transcript ?? found?.language }
        if isSame(transcript, found.language) { return found.language }
        let isClear = areClose(transcript, found.language)
            ? letters >= 1000 && found.confidence > 0.95
            : found.confidence > (letters >= 200 ? 0.65 : 0.9)
        return isClear ? found.language : transcript
    }

    /// Languages that are taken for each other. Persian and Urdu are not among them: `guess` tells
    /// those by their letters.
    private static let close = [["da", "no", "sv"], ["hr", "sr", "bs", "sl"], ["cs", "sk"], ["id", "ms"], ["es", "gl", "ca"], ["pt", "gl"], ["bg", "mk"], ["hi", "mr", "ne"]]

    private static func areClose(_ one: String, _ other: String) -> Bool {
        close.contains { group in group.contains { isSame($0, one) } && group.contains { isSame($0, other) } }
    }

    /// The first characters of the texts with spaces between them, without putting together
    /// more of a long transcript than that takes.
    static func sample(_ texts: some Sequence<String>, characters: Int) -> String {
        var sample = ""
        // Added up from the parts. Two characters can become one where parts meet, so the
        // whole is counted once this says there is enough.
        var about = 0
        var wanted = characters + 1
        var isFirst = true
        for text in texts {
            if !isFirst {
                sample += " "
                about += 1
            }
            isFirst = false
            sample += text
            about += text.count
            guard about >= wanted else { continue }
            let count = sample.count
            // One more than is taken: what follows can still change the last one.
            if count > characters { break }
            wanted = about + characters + 1 - count
        }
        return String(sample.prefix(characters))
    }

    /// A word said several times in a row, once. "Na na na" and "da da da" in an English
    /// recording were taken for Dutch with 93% confidence.
    static func withoutRepeats(_ text: String) -> String {
        var words: [Substring] = []
        var last = ""
        for word in text.split(whereSeparator: \.isWhitespace) {
            let plain = word.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if !plain.isEmpty, plain == last { continue }
            words.append(word)
            last = plain
        }
        return words.joined(separator: " ")
    }

    static func guess(_ text: String) -> (language: String, confidence: Double)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(withoutRepeats(text))
        let found = recognizer.languageHypotheses(withMaximum: 3)
        guard let best = found.max(by: { $0.value < $1.value }) else { return nil }
        // The system knows no Persian and takes it for Arabic or for Urdu, with full confidence. The
        // letters tell. Some keyboards write Persian with the Arabic forms of two of them.
        if best.key == .arabic || best.key == .urdu {
            if hasOwnLetters(text, "ur") { return ("ur", min(1, (found[.arabic] ?? 0) + (found[.urdu] ?? 0))) }
            if text.count(where: { "پچژگکی".contains($0) }) > text.count(where: { "كيىة".contains($0) }) || hasOwnLetters(text, "fa") {
                return ("fa", min(1, (found[.arabic] ?? 0) + (found[.urdu] ?? 0)))
            }
        }
        return (best.key.rawValue, best.value)
    }

    static func isSame(_ one: String, _ other: String) -> Bool {
        func code(_ language: String) -> String? { Locale(identifier: language).language.languageCode?.identifier }
        // Norwegian has two names.
        func plain(_ code: String?) -> String? { code == "nb" || code == "nn" ? "no" : code }
        return plain(code(one)) == plain(code(other))
    }

    /// Whether the finished text is clearly in another language than `language`.
    static func isUnsure(_ text: SummaryText, language: String) -> Bool {
        let words = ([text.overview] + text.sections.flatMap { $0.items.map(\.text) }).joined(separator: " ")
        guard let found = guess(words), found.confidence > 0.8 else { return false }
        return !isSame(found.language, language)
    }
}
