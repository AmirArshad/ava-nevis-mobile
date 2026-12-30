import AVCore
import Foundation

/// The words of a text as they are compared: lower case, without marks. Scripts written
/// without spaces give one word a character.
enum Words {
    static func of(_ text: String) -> [String] {
        var result: [String] = []
        var word = ""
        func end() {
            if !word.isEmpty { result.append(word) }
            word = ""
        }
        for character in text.lowercased() {
            guard character.isLetter || character.isNumber else { end(); continue }
            if isWrittenWithoutSpaces(character) {
                end()
                result.append(String(character))
            } else {
                word.append(character)
            }
        }
        end()
        return result
    }

    private static func isWrittenWithoutSpaces(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        // Thai to Myanmar and Khmer, kana, and the Chinese characters. Korean has spaces.
        return (0x0E00...0x109F).contains(value) || (0x1780...0x17FF).contains(value) || (0x3040...0x30FF).contains(value)
            || (0x3400...0x9FFF).contains(value) || (0xF900...0xFAFF).contains(value) || (0x20000...0x3FFFF).contains(value)
    }

    /// The numbers in a text, each run of digits by itself: "2,400" is "2" and "400".
    static func numbers(_ text: String) -> Set<String> {
        Set(text.split { !$0.isNumber }.map { run in
            // "٤" and "4" are one number.
            run.map { character in character.wholeNumberValue.map(String.init) ?? String(character) }.joined()
        })
    }

    static func pairs(_ words: [String]) -> [String] { zip(words, words.dropFirst()).map { "\($0) \($1)" } }
}

/// A stretch of speech that is never divided.
struct Passage: Codable, Hashable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var speaker: String?
    var text: String

    /// The lines of a transcript, a very long one in several.
    static func all(of segments: [TranscriptSegment], longest: Int = 600) -> [Passage] {
        segments.flatMap { segment -> [Passage] in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [] }
            return parts(of: text, longest: longest).map {
                Passage(start: segment.start, end: segment.end, speaker: segment.speaker, text: $0)
            }
        }
    }

    private static func parts(of text: String, longest: Int) -> [String] {
        guard text.count > longest else { return [text] }
        var parts: [String] = []
        var rest = Substring(text)
        // Never counts the rest: a foreign file can hold one line of megabytes.
        while let limit = rest.index(rest.startIndex, offsetBy: longest, limitedBy: rest.endIndex), limit < rest.endIndex {
            let cut = rest[..<limit].lastIndex { ".!?。！？؟".contains($0) } ?? rest[..<limit].lastIndex(of: " ") ?? rest.index(before: limit)
            parts.append(String(rest[...cut]))
            rest = rest[rest.index(after: cut)...]
        }
        parts.append(String(rest))
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// A piece of the transcript that the model gets in one go.
struct Piece: Codable, Hashable, Sendable {
    var passages: [Passage]

    var range: SummaryRange {
        SummaryRange(start: passages.first?.start ?? 0, end: max(passages.first?.start ?? 0, passages.last?.end ?? 0))
    }

    /// A paragraph for each stretch of time. The speaker is named where it changes.
    func text(paragraph seconds: TimeInterval) -> String {
        var lines: [String] = []
        var began = -TimeInterval.infinity
        var speaker: String?
        for passage in passages {
            let isNew = passage.start - began >= seconds
            var text = passage.text
            if let name = passage.speaker, isNew || name != speaker { text = "\(name): \(text)" }
            speaker = passage.speaker
            if isNew || lines.isEmpty {
                began = passage.start
                lines.append(text)
            } else {
                lines[lines.count - 1] += " " + text
            }
        }
        return lines.joined(separator: "\n")
    }

    var halves: (Piece, Piece)? {
        guard passages.count > 1 else { return nil }
        let total = passages.reduce(0) { $0 + $1.text.count }
        var before = 0
        var cut = 0
        while cut < passages.count - 1, before < total / 2 || cut == 0 {
            before += passages[cut].text.count
            cut += 1
        }
        return (Piece(passages: Array(passages[..<cut])), Piece(passages: Array(passages[cut...])))
    }

    /// As few pieces as fit, all of about one size: a short rest makes a poor summary.
    static func split(_ passages: [Passage], sizes: [Int], limit: Int) -> [Piece] {
        let total = sizes.reduce(0, +)
        guard total > 0, limit > 0 else { return passages.isEmpty ? [] : [Piece(passages: passages)] }
        let count = Int((Double(total) * 1.05 / Double(limit)).rounded(.up))
        let share = total / count + 1
        var pieces: [Piece] = []
        var current: [Passage] = []
        var used = 0
        for (passage, size) in zip(passages, sizes) {
            if !current.isEmpty, used + size > limit || used >= share {
                pieces.append(Piece(passages: current))
                current = []
                used = 0
            }
            current.append(passage)
            used += size
        }
        if !current.isEmpty { pieces.append(Piece(passages: current)) }
        return pieces
    }
}

enum QuestionMark {
    /// By its number: for Swift the Greek one is the same character as a semicolon. In Greek a semicolon asks too.
    static func isIn(_ text: String, _ language: String) -> Bool {
        text.unicodeScalars.contains { ["?", "？", "؟", "\u{37E}"].contains($0) || $0 == ";" && Locale.Language(identifier: language).languageCode == .greek }
    }
}

/// Finds the words a model quotes in the piece it was given.
struct QuoteFinder {
    private let passages: [Passage]
    /// Every pair of neighbouring words, with the passages and the sentences they are in.
    private let pairs: [(pair: String, passage: ClosedRange<Int>, sentence: ClosedRange<Int>)]
    private let words: [(word: String, passage: Int, sentence: Int)]
    /// In their order. One can go on in the next passage, but not with another speaker.
    let sentences: [String]

    init(_ piece: Piece, language: String) {
        passages = piece.passages
        var words: [(word: String, passage: Int, sentence: Int)] = [], sentences: [String] = []
        var isOver = true, speaker: String?
        for (index, passage) in passages.enumerated() {
            if passage.speaker != speaker { isOver = true }
            speaker = passage.speaker
            for part in Self.parts(passage.text, language) {
                if isOver { sentences.append(part) } else { sentences[sentences.count - 1] += " " + part }
                words += Words.of(part).map { ($0, index, sentences.count - 1) }
                isOver = part.last.map { Self.isEnd($0, language) } ?? false
            }
        }
        (self.words, self.sentences) = (words, sentences)
        pairs = zip(words, words.dropFirst()).map { ("\($0.word) \($1.word)", $0.passage...$1.passage, $0.sentence...$1.sentence) }
    }

    /// Cut after each mark that ends a sentence. The full stop in "3.5" does not.
    private static func parts(_ text: String, _ language: String) -> [String] {
        var parts: [String] = [], part = ""
        for (index, character) in zip(text.indices, text) {
            part.append(character)
            let next = text.index(after: index)
            if isEnd(character, language), next == text.endIndex || text[next].isWhitespace || "。！？".contains(character) {
                parts.append(part)
                part = ""
            }
        }
        return (parts + [part]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func isEnd(_ character: Character, _ language: String) -> Bool {
        ".!…۔。！".contains(character) || QuestionMark.isIn(String(character), language)
    }

    struct Place: Hashable {
        /// Of the best place, 0...1.
        var share: Double
        var first: Int
        var last: Int
    }

    /// Where most of the quote stands together.
    func place(of quote: String) -> Place? { match(quote)?.place }

    /// The same, with the sentences it stands in.
    func match(_ quote: String) -> (place: Place, sentences: ClosedRange<Int>)? {
        let words = Words.of(quote)
        let wanted = Set(Words.pairs(words))
        guard !wanted.isEmpty else { return nil }
        let hits = pairs.enumerated().filter { wanted.contains($0.element.pair) }
        let window = words.count * 3 / 2 + 2
        var best: (place: Place, sentences: ClosedRange<Int>)?
        var shortest = 0
        for (number, hit) in hits.enumerated() {
            var found: Set<String> = []
            var last = hit
            for next in hits[number...] {
                guard next.offset - hit.offset < window else { break }
                // The same two words again belong to another sentence.
                if found.insert(next.element.pair).inserted { last = next }
            }
            let share = Double(found.count) / Double(wanted.count)
            let length = last.offset - hit.offset
            // Of two places with as much of the quote, the one where it stands closer together.
            if share > best?.place.share ?? 0 || share == best?.place.share && length < shortest {
                best = (Place(share: share, first: hit.element.passage.lowerBound, last: last.element.passage.upperBound), hit.element.sentence.lowerBound...last.element.sentence.upperBound)
                shortest = length
            }
        }
        return best
    }

    /// What one person said, when the quote has these words one after the other. It is given in whole sentences and as
    /// the transcript has it: "We should cancel the order" can be the end of "I never said".
    func quotation(_ quote: String) -> (text: String, place: Place)? {
        var quote = quote.trimmingCharacters(in: Self.around)
        // A model that copies takes the name with it.
        if let name = Set(passages.compactMap(\.speaker)).first(where: { quote.hasPrefix("\($0):") }) {
            quote = quote.dropFirst(name.count + 1).trimmingCharacters(in: Self.around)
        }
        let wanted = Words.of(quote)
        // Two or three words are no quotation, and are found everywhere.
        guard wanted.count >= 4, wanted.count <= words.count else { return nil }
        for start in 0...words.count - wanted.count {
            let part = words[start..<start + wanted.count]
            guard part.elementsEqual(wanted, by: { $0.word == $1 }) else { continue }
            let place = Place(share: 1, first: part.first!.passage, last: part.last!.passage)
            guard Set(passages[place.first...place.last].map(\.speaker)).count == 1 else { continue }
            let text = sentences[part.first!.sentence...part.last!.sentence].joined(separator: " ")
            // Without full stops a sentence has no end, and that is no quotation.
            if Words.of(text).count <= Self.longestQuotation {
                let whole = words.filter { (part.first!.sentence...part.last!.sentence).contains($0.sentence) }
                return (text, Place(share: 1, first: whole.first!.passage, last: whole.last!.passage))
            }
        }
        return nil
    }

    private static let longestQuotation = 45
    private static let around = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”„«»‘’"))

    /// `nil` also when it goes over from one to another.
    func speaker(of place: Place) -> String? {
        let speakers = Set(passages[place.first...place.last].map(\.speaker))
        return speakers.count == 1 ? speakers.first! : nil
    }

    /// These words one after the other, by one person and in one sentence. Nothing is said too.
    func says(_ text: String) -> Bool {
        let wanted = Words.of(text)
        return wanted.isEmpty || words.indices.contains { start in
            let part = words[start...].prefix(wanted.count)
            return part.elementsEqual(wanted) { $0.word == $1 } && zip(part, part.dropFirst()).allSatisfy {
                $0.sentence == $1.sentence || isShortened($0.word, sentences[$0.sentence]) && passages[$0.passage].speaker == passages[$1.passage].speaker
            }
        }
    }

    /// The full stop of "Dr." and "J." ends no sentence.
    private func isShortened(_ word: String, _ sentence: String) -> Bool {
        sentence.hasSuffix(".") && (word.count == 1 || ["dr", "mr", "mrs", "ms", "st", "prof", "jr", "sr", "mt"].contains(word))
    }

    /// Where a name of one word was said first.
    func place(ofName name: String) -> Place? {
        let wanted = Words.of(name)
        guard wanted.count == 1, let found = words.first(where: { $0.word == wanted[0] }) else { return nil }
        return Place(share: 1, first: found.passage, last: found.passage)
    }

    func time(of place: Place) -> TimeInterval { passages[place.first].start }

    func text(of place: Place) -> String { passages[place.first...place.last].map(\.text).joined(separator: " ") }
}
