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

    private struct Linear: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }
}
