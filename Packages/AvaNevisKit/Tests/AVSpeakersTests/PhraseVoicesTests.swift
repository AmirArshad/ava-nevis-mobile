import AVCore
@testable import AVSpeakers
import Foundation
import Testing

/// Made-up voices: two directions, and phrases that lie close to one of them.
@Suite struct PhraseVoicesTests {
    private static let one: [Float] = [1, 0, 0.1], two: [Float] = [0, 1, 0.1]
    private static let unclear: [Float] = [1, 1, 0]

    private func turn(_ start: Double, _ end: Double, _ voice: Int) -> SpeakerTurn { SpeakerTurn(start: start, end: end, voice: voice) }

    @Test func shortTurnsHeardAsOneVoiceGoToTheRightSpeaker() {
        // One speaks alone, then each phrase is said and repeated, and the engine hears only the second.
        let turns = [turn(0, 12, 0), turn(12, 24, 1)]
        let phrases = [0.0..<5, 6.0..<11] + (0..<8).map { 12 + Double($0) * 1.5 ..< 13.2 + Double($0) * 1.5 }
        let sounds = [Self.one, Self.one] + (0..<8).map { $0.isMultiple(of: 2) ? Self.one : Self.two }
        let found = PhraseVoices.corrected(turns, phrases: phrases, sounds: sounds)
        for (index, phrase) in phrases.enumerated() {
            let voices = Set(found.filter { $0.end > phrase.lowerBound && $0.start < phrase.upperBound }.map(\.voice))
            #expect(voices == [index < 2 || index.isMultiple(of: 2) ? 0 : 1])
        }
    }

    @Test func aPhraseThatFitsBothStaysAsTheEngineHasIt() {
        let turns = [turn(0, 4, 0), turn(4, 8, 1), turn(8, 10, 1)]
        #expect(PhraseVoices.corrected(turns, phrases: [0..<4, 4..<8, 8..<10], sounds: [Self.one, Self.two, Self.unclear]) == [turn(0, 4, 0), turn(4, 10, 1)])
    }

    @Test func speechWithoutATurnGetsOneAndAVoiceOverItIsCut() {
        let turns = [turn(0, 4, 0), turn(5, 9, 1), turn(8, 13, 0)]
        let found = PhraseVoices.corrected(turns, phrases: [0..<4, 5..<9, 10..<11, 14..<15], sounds: [Self.one, Self.two, Self.two, Self.one])
        #expect(found == [turn(0, 4, 0), turn(5, 9, 1), turn(9, 10, 0), turn(10, 11, 1), turn(11, 13, 0), turn(14, 15, 0)])
    }

    @Test func aPhraseInWhichTwoSpeakAtOnceIsLeftAlone() {
        let turns = [turn(0, 4, 0), turn(5, 9, 1), turn(10, 12, 0), turn(10.5, 12, 1)]
        #expect(PhraseVoices.corrected(turns, phrases: [0..<4, 5..<9, 10..<12], sounds: [Self.one, Self.two, Self.two]) == turns)
    }

    /// Somebody says "yes" inside a longer phrase of somebody else.
    @Test func aShortTurnTheEngineHeardCanBeKept() {
        let turns = [turn(0, 4, 0), turn(5, 9, 1), turn(10, 12, 0), turn(12, 13, 1), turn(13, 15, 0), turn(20, 24, 1)]
        let phrases = [0.0..<4, 5..<9, 10..<16, 20..<24], sounds = [Self.one, Self.two, Self.one, Self.one]
        #expect(PhraseVoices.corrected(turns, phrases: phrases, sounds: sounds) == [turn(0, 4, 0), turn(5, 9, 1), turn(10, 16, 0), turn(20, 24, 0)])
        // What has no turn still gets one, and a long turn is still put right.
        #expect(PhraseVoices.corrected(turns, phrases: phrases, sounds: sounds, keepingTurnsUnder: 1.5)
            == [turn(0, 4, 0), turn(5, 9, 1), turn(10, 12, 0), turn(12, 13, 1), turn(13, 16, 0), turn(20, 24, 0)])
    }

    @Test func shortTurnsOverEachOtherAreAllKept() {
        let turns = [turn(0, 4, 0), turn(5, 9, 1), turn(10, 11.4, 1), turn(10.5, 11, 0), turn(14, 15, 1)]
        let found = PhraseVoices.corrected(turns, phrases: [0..<4, 5..<9, 9.5..<15.5], sounds: [Self.one, Self.two, Self.one], keepingTurnsUnder: 1.5)
        #expect(found == [turn(0, 4, 0), turn(5, 9, 1), turn(9.5, 10, 0), turn(10, 11.4, 1), turn(10.5, 11, 0), turn(11.4, 14, 0), turn(14, 15, 1), turn(15, 15.5, 0)])
    }

    @Test func withoutTwoVoicesOrUsableSoundsNothingChanges() {
        let alone = [turn(0, 4, 0), turn(5, 9, 0)], both = [turn(0, 4, 0), turn(5, 9, 1)]
        #expect(PhraseVoices.corrected(alone, phrases: [0..<4, 5..<9], sounds: [Self.one, Self.two]) == alone)
        #expect(PhraseVoices.corrected(both, phrases: [], sounds: []) == both)
        #expect(PhraseVoices.corrected(both, phrases: [0..<4, 5..<9], sounds: [Self.one, [.nan, 0, 0]]) == both)
        #expect(PhraseVoices.corrected(both, phrases: [0..<4, 5..<9], sounds: [Self.one, [0, 0, 0]]) == both)
        #expect(PhraseVoices.corrected(both, phrases: [0..<4, 5..<9], sounds: [Self.one]) == both)
    }

    @Test func onlyPhrasesInsideTheAudioAndLongEnoughAreHeard() {
        #expect(PhraseVoices.usable([0..<0.3, 1..<2, 1.5..<3, 3..<3.4, 9..<12, 12..<14], duration: 10) == [1..<2, 2..<3, 9..<10])
    }
}
