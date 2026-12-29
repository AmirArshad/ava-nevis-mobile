import AVCore
import Foundation

/// Which speaker said which words of a transcript. Pure, and it never touches a word: it only
/// says where a line is split and what label each part gets.
enum SpeakerLabelling {
    /// A line with what is known about the times inside it.
    struct Line: Hashable {
        var segment: TranscriptSegment
        /// The parts with a time of their own, which together are the text of the line. Empty
        /// when only the line has one.
        var parts: [Part]
        /// The parts are words, not longer pieces.
        var partsAreWords: Bool

        struct Part: Hashable {
            var start: TimeInterval
            var end: TimeInterval
            var text: String
            /// There is a space before it in the line.
            var spaceBefore: Bool
        }
    }

    struct Piece: Hashable {
        var segment: TranscriptSegment
        /// It is the rest of the line before it, split off here.
        var continues = false
        /// The two were parted by a space.
        var spaced = true
    }

    /// Above this share of the first, a second voice at the same time leaves a word open.
    static let rival = 0.6
    /// How far a word may be from the nearest speech and still belong to it.
    static let reach: TimeInterval = 0.5
    /// The share one voice must have of a longer piece, which cannot be split.
    static let majority = 0.75
    /// Shorter leftovers between two parts of the same speaker are theirs.
    static let gap: TimeInterval = 1

    // MARK: Lines with their parts

    /// A segment whose words are the text of it, in order; otherwise one without parts.
    static func line(_ segment: TranscriptSegment, partsAreWords: Bool = true) -> Line {
        let whole = Line(segment: segment, parts: [], partsAreWords: false)
        guard let words = segment.words, !words.isEmpty else { return whole }
        let text = segment.text
        var parts: [Line.Part] = []
        var kept: [WordTiming] = []
        var end = text.startIndex
        for word in words {
            let wanted = TextRules.trimmed(word.text)
            guard !wanted.isEmpty else { continue }
            guard word.start.isFinite, word.end.isFinite, let found = text.range(of: wanted, options: .literal, range: end..<text.endIndex),
                  text[end..<found.lowerBound].unicodeScalars.allSatisfy(TextRules.isSpace)
            else { return whole }
            parts.append(Line.Part(
                start: word.start, end: max(word.start, word.end), text: String(text[found]), spaceBefore: found.lowerBound > end
            ))
            kept.append(word)
            end = found.upperBound
        }
        guard !parts.isEmpty, text[end...].unicodeScalars.allSatisfy(TextRules.isSpace) else { return whole }
        var timed = segment
        timed.words = kept
        return Line(segment: timed, parts: parts, partsAreWords: partsAreWords)
    }

    /// Lines whose times are finer elsewhere: `cues` are pieces of the same words. `nil` when
    /// the two do not have the same words, or a cue goes over the end of a line.
    static func lines(_ lines: [TranscriptSegment], cues: [CaptionCue]) -> [(line: Line, cues: Range<Int>)]? {
        var result: [(Line, Range<Int>)] = []
        var next = 0
        for segment in lines {
            let first = next
            var missing = letters(segment.text)[...]
            while !missing.isEmpty {
                guard next < cues.count else { return nil }
                let cue = letters(cues[next].text)
                guard !cue.isEmpty, missing.starts(with: cue) else { return nil }
                missing = missing.dropFirst(cue.count)
                next += 1
            }
            var timed = segment
            timed.words = cues[first..<next].map {
                WordTiming(start: CaptionSidecar.seconds($0.startMs), end: CaptionSidecar.seconds($0.endMs), text: $0.text)
            }
            result.append((line(timed, partsAreWords: false), first..<next))
        }
        return next == cues.count ? result : nil
    }

    /// The text without white space.
    static func letters(_ text: String) -> [Unicode.Scalar] { text.unicodeScalars.filter { !TextRules.isSpace($0) } }

    // MARK: Phrases

    /// A longer silence between two words ends a phrase.
    static let pause: TimeInterval = 0.25
    /// Longer ones are cut: more than one can speak in them.
    static let longestPhrase: TimeInterval = 6

    /// Where the words of a line are said without a pause. None without times for words.
    static func phrases(_ line: Line) -> [Range<TimeInterval>] {
        guard line.partsAreWords else { return [] }
        var result: [Range<TimeInterval>] = []
        for part in line.parts {
            if let last = result.last, part.start - last.upperBound < pause, part.end - last.lowerBound <= longestPhrase {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, part.end)
            } else {
                result.append(part.start..<part.end)
            }
        }
        return result
    }

    // MARK: Who said it

    /// The turns, ready to be asked about one time after another.
    struct Voices {
        private let turns: [SpeakerTurn]
        /// For each turn, the latest end of it and all before it.
        private let latestEnds: [TimeInterval]

        init(_ turns: [SpeakerTurn]) {
            self.turns = turns.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }.sorted { $0.start < $1.start }
            var latest = -TimeInterval.infinity
            latestEnds = self.turns.map {
                latest = max(latest, $0.end)
                return latest
            }
        }

        /// The turns that can matter for this time, and some that do not.
        func near(_ start: TimeInterval, _ end: TimeInterval) -> ArraySlice<SpeakerTurn> {
            func firstIndex(_ isPast: (Int) -> Bool) -> Int {
                var low = 0, high = turns.count
                while low < high {
                    let middle = (low + high) / 2
                    if isPast(middle) { high = middle } else { low = middle + 1 }
                }
                return low
            }
            // Before this every turn has ended too early. The millisecond to spare is for rounding:
            // what asks compares the distance, `start - turn.end <= reach`.
            let from = firstIndex { latestEnds[$0] >= start - reach - 0.001 }
            return turns[from..<max(from, firstIndex { turns[$0].start > end + reach })]
        }

        /// How long each voice speaks in this time, the longest first.
        private func shares(_ start: TimeInterval, _ end: TimeInterval) -> [(voice: Int, time: TimeInterval)] {
            var shares: [Int: TimeInterval] = [:]
            for turn in near(start, end) {
                let time = min(turn.end, end) - max(turn.start, start)
                if time > 0 { shares[turn.voice, default: 0] += time }
            }
            return shares.map { ($0.key, $0.value) }.sorted { ($0.time, $1.voice) > ($1.time, $0.voice) }
        }

        func word(_ start: TimeInterval, _ end: TimeInterval) -> Int? {
            // An engine can give a word no length.
            let end = max(end, start + 0.02)
            let shares = shares(start, end)
            if let first = shares.first {
                return shares.count > 1 && shares[1].time >= rival * first.time ? nil : first.voice
            }
            return near(start, end).map { (voice: $0.voice, away: max($0.start - end, start - $0.end)) }
                .filter { $0.away <= reach }.min { $0.away < $1.away }?.voice
        }

        /// For a piece that several can have said.
        func stretch(_ start: TimeInterval, _ end: TimeInterval) -> Int? {
            let shares = shares(start, max(end, start + 0.02))
            guard let first = shares.first else { return nil }
            return first.time >= majority * shares.reduce(0) { $0 + $1.time } ? first.voice : nil
        }
    }

    /// The voice of every part of every line. A line without parts counts as one.
    private static func voices(_ lines: [Line], _ turns: [SpeakerTurn]) -> [[Int?]] {
        let voices = Voices(turns)
        return lines.map { line in
            guard !line.parts.isEmpty else { return [voices.stretch(line.segment.start, line.segment.end)] }
            guard line.partsAreWords else { return line.parts.map { voices.stretch($0.start, $0.end) } }
            var result = line.parts.map { voices.word($0.start, $0.end) }
            // A doubtful word in the middle of what somebody says is no line of its own.
            var index = 0
            while index < result.count {
                guard result[index] == nil else { index += 1; continue }
                let after = result[index...].firstIndex { $0 != nil } ?? result.count
                if index > 0, after < result.count, result[index - 1] == result[after],
                   line.parts[after - 1].end - line.parts[index].start <= gap {
                    for open in index..<after { result[open] = result[after] }
                }
                index = after
            }
            return result
        }
    }

    // MARK: The labelled transcript

    struct Labelled: Hashable {
        var pieces: [Piece]
        /// For each line, the label of each of its parts.
        var parts: [[String?]]
        /// How many speakers have words. With fewer than two there are no labels.
        var speakerCount: Int
        /// The label of a voice, also of a single one. A voice without words has none.
        var labels: [Int: String]
    }

    static func label(_ lines: [Line], with turns: [SpeakerTurn]) -> Labelled {
        let voices = voices(lines, turns)
        // Numbered in the order they first have words. The desktop's labels end at 99.
        var labels: [Int: String] = [:]
        for case let voice? in voices.joined() where labels[voice] == nil && labels.count < 99 { labels[voice] = "Speaker \(labels.count + 1)" }
        let parts = labels.count < 2 ? voices.map { $0.map { _ in nil } } : voices.map { $0.map { $0.flatMap { labels[$0] } } }
        return Labelled(pieces: zip(lines, parts).flatMap(split), parts: parts, speakerCount: labels.count, labels: labels)
    }

    private static func split(_ line: Line, _ labels: [String?]) -> [Piece] {
        var whole = line.segment
        whole.speaker = labels.first ?? nil
        if !line.partsAreWords { whole.words = nil }
        guard !line.parts.isEmpty, Set(labels).count > 1 else { return [Piece(segment: whole)] }
        var pieces: [Piece] = []
        for (index, part) in line.parts.enumerated() {
            let word = WordTiming(start: part.start, end: part.end, text: line.partsAreWords ? line.segment.words?[index].text ?? part.text : part.text)
            if index > 0, labels[index] == labels[index - 1] {
                pieces[pieces.count - 1].segment.text += (part.spaceBefore ? " " : "") + part.text
                pieces[pieces.count - 1].segment.end = max(pieces[pieces.count - 1].segment.end, part.end)
                pieces[pieces.count - 1].segment.words?.append(word)
            } else {
                pieces.append(Piece(
                    segment: TranscriptSegment(
                        start: index == 0 ? line.segment.start : part.start, end: max(part.start, part.end), text: part.text,
                        speaker: labels[index], words: line.partsAreWords ? [word] : nil
                    ),
                    continues: index > 0, spaced: part.spaceBefore
                ))
            }
        }
        pieces[pieces.count - 1].segment.end = max(pieces[pieces.count - 1].segment.end, line.segment.end)
        return pieces
    }

    /// The lines as they were before they were split and labelled.
    static func joined(_ pieces: [Piece]) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        for piece in pieces {
            var segment = piece.segment
            segment.speaker = nil
            guard piece.continues, var line = result.last, (line.words == nil) == (segment.words == nil) else {
                result.append(segment)
                continue
            }
            line.text += (piece.spaced ? " " : "") + segment.text
            line.end = max(line.end, segment.end)
            if let words = segment.words { line.words?.append(contentsOf: words) }
            result[result.count - 1] = line
        }
        return result
    }
}
