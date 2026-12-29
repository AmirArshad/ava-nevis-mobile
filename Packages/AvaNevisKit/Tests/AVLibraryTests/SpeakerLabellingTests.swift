import AVCore
@testable import AVLibrary
import Testing

/// Who said which words, without a file.
@Suite struct SpeakerLabellingTests {
    /// Words of half a second, one after the other.
    static func spoken(_ text: String, from start: Double = 0) -> TranscriptSegment {
        let words = text.split(separator: " ").enumerated().map {
            WordTiming(start: start + Double($0) / 2, end: start + Double($0) / 2 + 0.45, text: String($1))
        }
        return TranscriptSegment(start: start, end: words.last!.end, text: text, words: words)
    }

    private func turn(_ start: Double, _ end: Double, _ voice: Int) -> SpeakerTurn { SpeakerTurn(start: start, end: end, voice: voice) }

    @Test func phrasesEndAtAPauseAndWithTheLineAndAreNotLong() {
        func phrases(_ words: [(Double, Double)]) -> [Range<Double>] {
            SpeakerLabelling.phrases(SpeakerLabelling.line(TranscriptSegment(
                start: 0, end: 60, text: words.map { _ in "a" }.joined(separator: " "), words: words.map { WordTiming(start: $0.0, end: $0.1, text: "a") }
            )))
        }
        #expect(phrases([(0, 0.4), (0.5, 1), (1.3, 2)]) == [0..<1, 1.3..<2])
        let seconds: [(Double, Double)] = (0..<8).map { (Double($0), Double($0 + 1)) }
        #expect(phrases(seconds) == [0..<6, 6..<8])
        #expect(SpeakerLabelling.phrases(SpeakerLabelling.line(TranscriptSegment(start: 0, end: 3, text: "No times."))).isEmpty)
    }

    private func label(_ segments: [TranscriptSegment], _ turns: [SpeakerTurn]) -> SpeakerLabelling.Labelled {
        SpeakerLabelling.label(segments.map { SpeakerLabelling.line($0) }, with: turns)
    }

    private func said(_ labelled: SpeakerLabelling.Labelled) -> [String] {
        labelled.pieces.map { "\($0.segment.speaker ?? "-"): \($0.segment.text)" }
    }

    @Test func aLineIsSplitWhereTheSpeakerChanges() {
        let line = Self.spoken("Are you coming? Yes, at nine.")
        let labelled = label([line], [turn(0, 1.5, 7), turn(1.5, 3, 3)])
        #expect(said(labelled) == ["Speaker 1: Are you coming?", "Speaker 2: Yes, at nine."])
        #expect(labelled.pieces[1].segment.start == 1.5 && labelled.pieces[1].segment.end == line.end)
        #expect(labelled.pieces[1].segment.words?.count == 3)
        #expect(SpeakerLabelling.joined(labelled.pieces) == [line])
    }

    @Test func oneSpeakerGetsNoLabel() {
        let line = Self.spoken("Just me here.")
        let labelled = label([line], [turn(0, 3, 0)])
        #expect(labelled.speakerCount == 1 && labelled.pieces == [SpeakerLabelling.Piece(segment: line)])
        #expect(label([line], []).speakerCount == 0)
    }

    /// Someone who coughs is nobody in the transcript.
    @Test func aVoiceWithoutWordsDoesNotCount() {
        let labelled = label([Self.spoken("One two three")], [turn(0, 2, 0), turn(30, 31, 1)])
        #expect(labelled.speakerCount == 1 && labelled.labels == [0: "Speaker 1"])
    }

    @Test func wordsSaidAtTheSameTimeStayOpen() {
        let labelled = label([Self.spoken("a b c d e f g h")], [turn(0, 3, 0), turn(1, 4, 1)])
        #expect(said(labelled) == ["Speaker 1: a b", "-: c d e f", "Speaker 2: g h"])
    }

    /// One doubtful word in the middle of a sentence is no line of its own.
    @Test func aDoubtfulWordBetweenTheSameSpeakersIsTheirs() {
        let labelled = label([Self.spoken("a b c d"), Self.spoken("x y", from: 4)], [turn(0, 2, 0), turn(1, 1.5, 1), turn(4, 5, 1)])
        #expect(said(labelled) == ["Speaker 1: a b c d", "Speaker 2: x y"])
    }

    @Test func aWordBesideTheTurnsBelongsToTheNearestWithinHalfASecond() {
        let labelled = label(
            [Self.spoken("near", from: 2.3), Self.spoken("far", from: 5), Self.spoken("other", from: 10)], [turn(0, 2, 0), turn(10, 11, 1)]
        )
        #expect(said(labelled) == ["Speaker 1: near", "-: far", "Speaker 2: other"])
    }

    /// Without times for the words nothing is split by guessing.
    @Test func aLineWithoutWordTimesGetsALabelOnlyWhenOneClearlySpeaks() {
        func line(_ start: Double) -> TranscriptSegment { TranscriptSegment(start: start, end: start + 10, text: "Long line") }
        let labelled = label([line(0), line(10), line(20)], [turn(0, 9, 0), turn(9, 10, 1), turn(10, 16, 0), turn(16, 20, 1), turn(20, 30, 1)])
        #expect(said(labelled) == ["Speaker 1: Long line", "-: Long line", "Speaker 2: Long line"])
    }

    /// A line whose words are not its text is never cut.
    @Test func wordsThatDoNotMatchTheTextAreNotUsed() {
        var line = Self.spoken("Are you coming? Yes.")
        line.words?[1].text = "they"
        #expect(SpeakerLabelling.line(line).parts.isEmpty)
        let labelled = label([line], [turn(0, 1.5, 0), turn(1.5, 3, 1)])
        #expect(labelled.pieces.map(\.segment.text) == ["Are you coming? Yes."])
    }

    @Test func aScriptWithoutSpacesIsPutTogetherAsItWas() {
        let line = TranscriptSegment(start: 0, end: 2, text: "你好再见", words: ["你", "好", "再", "见"].enumerated().map {
            WordTiming(start: Double($0) / 2, end: Double($0) / 2 + 0.4, text: $1)
        })
        let labelled = label([line], [turn(0, 1, 0), turn(1, 2, 1)])
        #expect(said(labelled) == ["Speaker 1: 你好", "Speaker 2: 再见"])
        #expect(SpeakerLabelling.joined(labelled.pieces) == [line])
    }

    /// Any turns at all: no word is lost, changed or moved, and the lines come back.
    @Test(arguments: 0..<40) func noWordIsEverChanged(seed: Int) {
        var random = Linear(state: UInt64(seed) &* 7919 &+ 13)
        let lines = (0..<30).map { index -> TranscriptSegment in
            let count = Int.random(in: 1...9, using: &random)
            return Self.spoken((0..<count).map { ["Ja,", "سلام", "well", "—", "3.5", "né?"][($0 + index) % 6] }.joined(separator: " "), from: Double(index) * 5)
        }
        let turns = (0..<60).map { _ -> SpeakerTurn in
            let start = Double.random(in: 0...150, using: &random)
            return turn(start, start + Double.random(in: 0...6, using: &random), Int.random(in: 0...4, using: &random))
        }
        let labelled = label(lines, turns)
        #expect(SpeakerLabelling.joined(labelled.pieces) == lines)
        #expect(labelled.pieces.flatMap { $0.segment.words ?? [] } == lines.flatMap { $0.words ?? [] })
    }

    /// The same answers as looking through every turn, also just inside and outside of reach.
    @Test(arguments: 0..<300) func theSameVoiceAsFoundAmongAllTurns(seed: Int) {
        var random = Linear(state: UInt64(seed) &* 104_729 &+ 7)
        // On a grid of tenths, so that equal starts and exact distances happen.
        func time(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &random)) / 10 }
        let turns = (0..<Int.random(in: 0...40, using: &random)).map { _ -> SpeakerTurn in
            let start = time(0...1000)
            // A few long ones, which hold others.
            let length = Int.random(in: 0..<8, using: &random) == 0 ? time(100...600) : time(0...30)
            return turn(start, start + length, Int.random(in: 0...3, using: &random))
        }
        var times = (0..<300).map { _ -> (Double, Double) in
            let start = time(0...1100)
            return (start, start + time(0...20))
        }
        for turn in turns {
            for distance in [SpeakerLabelling.reach, SpeakerLabelling.reach.nextUp, 0.501, 0] {
                times.append((turn.end + distance, turn.end + distance))
                times.append((turn.start - distance, turn.start - distance))
            }
        }
        let voices = SpeakerLabelling.Voices(turns)
        let all = AllTurns(turns)
        for (start, end) in times {
            #expect(voices.word(start, end) == all.word(start, end), "word \(start) \(end)")
            #expect(voices.stretch(start, end) == all.stretch(start, end), "stretch \(start) \(end)")
        }
    }

    /// The rules of `Voices` with nothing left out before they are applied.
    private struct AllTurns {
        let turns: [SpeakerTurn]

        init(_ turns: [SpeakerTurn]) { self.turns = turns.filter { $0.end > $0.start }.sorted { $0.start < $1.start } }

        private func near(_ end: Double) -> [SpeakerTurn] { turns.filter { $0.start <= end + SpeakerLabelling.reach } }

        private func shares(_ start: Double, _ end: Double) -> [(voice: Int, time: Double)] {
            var shares: [Int: Double] = [:]
            for turn in near(end) where min(turn.end, end) > max(turn.start, start) {
                shares[turn.voice, default: 0] += min(turn.end, end) - max(turn.start, start)
            }
            return shares.map { ($0.key, $0.value) }.sorted { ($0.time, $1.voice) > ($1.time, $0.voice) }
        }

        func word(_ start: Double, _ end: Double) -> Int? {
            let end = max(end, start + 0.02)
            let shares = shares(start, end)
            if let first = shares.first {
                return shares.count > 1 && shares[1].time >= SpeakerLabelling.rival * first.time ? nil : first.voice
            }
            return near(end).map { (voice: $0.voice, away: max($0.start - end, start - $0.end)) }
                .filter { $0.away <= SpeakerLabelling.reach }.min { $0.away < $1.away }?.voice
        }

        func stretch(_ start: Double, _ end: Double) -> Int? {
            let shares = shares(start, max(end, start + 0.02))
            guard let first = shares.first else { return nil }
            return first.time >= SpeakerLabelling.majority * shares.reduce(0) { $0 + $1.time } ? first.voice : nil
        }
    }

    /// Three hours: one person for an hour, then questions and answers of two seconds.
    @Test func aLongMonologueDoesNotMakeEveryLaterWordLookBackThroughIt() {
        let turns = [turn(0, 3600, 0)] + (0..<3600).map { turn(3600 + Double($0) * 2, 3602 + Double($0) * 2, ($0 + 1) % 2) }
        let words = (0..<27_000).map { WordTiming(start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.35, text: "word") }
        let voices = SpeakerLabelling.Voices(turns)
        let looked = words.reduce(0) { $0 + voices.near($1.start, $1.end).count }
        // A few turns for each word. Counted, so that the speed of the machine does not matter.
        #expect(looked < 5 * words.count)
        let lines = stride(from: 0, to: words.count, by: 10).map { first -> TranscriptSegment in
            let part = Array(words[first..<first + 10])
            return TranscriptSegment(start: part[0].start, end: part[9].end, text: part.map(\.text).joined(separator: " "), words: part)
        }
        let labelled = label(lines, turns)
        #expect(labelled.speakerCount == 2)
        #expect(labelled.pieces.first?.segment.speaker == "Speaker 1" && labelled.pieces.last?.segment.speaker == "Speaker 1")
    }

    private struct Linear: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }
}
