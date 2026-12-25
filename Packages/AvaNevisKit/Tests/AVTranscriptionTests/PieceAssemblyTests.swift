import AVCore
import Foundation
import Testing
@testable import AVTranscription

@Suite struct PieceAssemblyTests {
    private func piece(_ start: Double, _ text: String, length: Double = 0.3) -> TimedPiece {
        TimedPiece(start: start, end: start + length, text: text)
    }

    private func token(_ start: Double, _ text: String) -> TimedToken { TimedToken(start: start, end: start + 0.1, text: text) }

    @Test func tokensBecomeWords() {
        let words = PieceAssembly.words(from: [
            token(0, " Hel"), token(0.1, "lo"), token(0.2, ","), token(0.5, " "), token(0.6, "42"), token(0.8, " ok"), token(0.9, "."),
        ])
        #expect(words.map(\.text) == ["Hello,", "42", "ok."])
        #expect(words[0].start == 0)
        #expect(abs(words[0].end - 0.3) < 1e-9)
    }

    @Test func scriptsWithoutSpacesStayTimedPerTokenAndJoinWithoutSpaces() {
        let words = PieceAssembly.words(from: [token(0, "今日"), token(0.3, "は"), token(0.5, "。"), token(0.9, "雨")])
        #expect(words.map(\.text) == ["今日", "は。", "雨"])
        #expect(PieceAssembly.segments(from: words, withWords: true).map(\.text) == ["今日は。", "雨"])
    }

    @Test func aWordCutByTheEdgeComesWholeFromTheEarlierWindow() {
        // The later window heard only the end of "everything".
        let added = PieceAssembly.join(
            previous: [piece(29, "about"), piece(29.8, "everything", length: 0.6)],
            lookahead: [piece(30.5, "here")],
            following: [piece(29.1, "out"), piece(29.9, "thing"), piece(30.5, "here"), piece(31, "now")],
            seam: 30
        )
        #expect(added.map(\.text) == ["here", "now"])
    }

    @Test func aWordBothWindowsClaimIsKeptOnce() {
        let one = PieceAssembly.join(previous: [piece(29.95, "Yes.")], lookahead: [], following: [piece(30.03, "yes"), piece(30.6, "we")], seam: 30)
        #expect(one.map(\.text) == ["we"])
        let two = PieceAssembly.join(
            previous: [piece(29.5, "going"), piece(29.9, "home")], lookahead: [],
            following: [piece(30.0, "going"), piece(30.3, "home"), piece(30.8, "now")], seam: 30
        )
        #expect(two.map(\.text) == ["now"])
    }

    @Test func aWordNeitherWindowClaimsIsPutBack() {
        let added = PieceAssembly.join(
            previous: [piece(29, "we")], lookahead: [piece(30.05, "agreed")],
            following: [piece(29.92, "agreed"), piece(30.5, "today")], seam: 30
        )
        #expect(added.map(\.text) == ["agreed", "today"])
    }

    @Test func aTrulyRepeatedWordSurvives() {
        let added = PieceAssembly.join(previous: [piece(29.7, "very")], lookahead: [piece(30.05, "very")], following: [piece(30.05, "very"), piece(30.4, "good")], seam: 30)
        #expect(added.map(\.text) == ["very", "good"])
    }

    @Test func timeNeverRunsBackwards() {
        let added = PieceAssembly.join(previous: [piece(30.4, "late")], lookahead: [], following: [piece(30.1, "early")], seam: 30)
        #expect(added[0].start == 30.4)
        #expect(added[0].end >= added[0].start)
    }

    @Test func segmentsFollowTheDesktopRules() {
        let sentence = PieceAssembly.segments(from: [piece(0, "Hello"), piece(0.4, "there."), piece(0.8, "Next"), piece(2.5, "pause")], withWords: true)
        #expect(sentence.map(\.text) == ["Hello there.", "Next", "pause"])
        #expect(sentence[0].words?.count == 2)
        #expect(sentence[0].start == 0 && abs(sentence[0].end - 0.7) < 1e-9)

        let long = PieceAssembly.segments(from: (0..<50).map { piece(Double($0) * 0.5, "a") }, withWords: false)
        #expect(long.count == 2)
        #expect(long.allSatisfy { $0.end - $0.start <= 20 && $0.words == nil })
    }
}
