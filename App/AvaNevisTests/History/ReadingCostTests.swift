import AVCore
import Foundation
import Testing
@testable import AvaNevis

/// What the reader and the player work out once instead of each time they are drawn.
@Suite struct TextDirectionTests {
    /// The direction as each line used to find it for itself, on every render.
    private func reference(_ text: String) -> Bool? {
        guard let first = text.range(of: #"[\p{bc=L}\p{bc=R}\p{bc=AL}]"#, options: .regularExpression) else { return nil }
        return text[first].range(of: #"[\p{bc=R}\p{bc=AL}]"#, options: .regularExpression) != nil
    }

    private static let texts = [
        "", " ", "\n", "Hello", "hello", "(Hello) سلام", "123", "12:30, 45%", "۱۲۳", "١٢٣", "... !? -",
        "جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟", "هل نبدأ الآن؟", "שלום עולם", "«سلام»", "10 سلام", "۱۰ Notes", "10 Notes",
        "Yes, I saw یادداشت‌ها in the shared folder.", "یادداشت Yes", "🎙️", "🎙️ Hello", "🎙️ سلام", "👩‍👩‍👧 שלום", "1️⃣ سلام", "🇮🇷 ایران",
        "\u{200F}Hello", "\u{200E}سلام", "\u{202B}Hello", "\u{2067}abc", "\u{0301}سلام", "e\u{0301} سلام", "\u{0301}abc",
        "é", "Ünal", "Привет", "你好", "こんにちは", "한국어", "ª", "µ", "¹²³ سلام", "½ שלום", "_سلام", "[سلام] abc", "~`^|\\{}<> سلام",
        "ܫܠܡܐ", "ދިވެހި", "ߒߞߏ", "𞤀𞤣𞤤𞤢𞤥", "𐤀𐤁", "𝒜 سلام", "\u{0}سلام", "\u{7F}abc", "ـ", "ﷺ", "₪5", "﷼5", "5€ سلام",
    ]

    @Test(arguments: texts) func theDirectionIsTheSameAsBefore(_ text: String) {
        #expect(text.isRightToLeft == reference(text))
    }

    @Test func everyCharacterAloneAndAfterADigitIsTheSameAsBefore() {
        // All of the first plane's scripts that matter, and everything in ASCII and Latin-1.
        for value in Array(UInt32(0)...0x08FF) + Array(0x1E00...0x206F) + Array(0xFB1D...0xFDFF) + Array(0xFE70...0xFEFF) {
            guard let scalar = Unicode.Scalar(value) else { continue }
            for text in [String(scalar), "1 \(scalar)", "\(scalar)a", "\(scalar)א"] where text.isRightToLeft != reference(text) {
                Issue.record("U+\(String(value, radix: 16)) in \(text.debugDescription)")
            }
        }
    }

    @Test func theTimelineKnowsTheDirectionOfEachLine() {
        let segments = Self.texts.enumerated().map { TranscriptSegment(start: Double($0.offset), end: Double($0.offset) + 1, text: $0.element) }
        let timeline = ReadingTimeline(segments: segments, gaps: [], markers: [])
        let known: [Bool?] = timeline.entries.compactMap { if case .line(_, _, let isRightToLeft) = $0 { .some(isRightToLeft) } else { nil } }
        #expect(known == Self.texts.map(reference))
        #expect(known.count == Self.texts.count)
    }
}

@MainActor @Suite struct SpokenDurationTests {
    private func reference(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds.isFinite ? seconds.rounded(.down) : 0))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    @Test func everyPositionIsSpokenAsBefore() {
        let positions = [0, -0.0, -0.4, -1, -90, 0.1, 0.999, 1, 1.5, 59.99, 60, 61.2, 3_599.9, 3_600, 3_661, 36_000.5, 400_000, .nan, .infinity, -.infinity]
        for _ in 0..<2 {
            for position in positions { #expect(DurationText.spoken(position) == reference(position)) }
        }
        // More than are kept, forwards and back.
        for second in Array(0..<600) + (0..<600).reversed() {
            #expect(DurationText.spoken(Double(second) + 0.3) == reference(Double(second)))
        }
    }

    @Test func aMinuteOfPlaybackIsFormattedOncePerSecond() {
        var formatted: [TimeInterval] = []
        let spoken = SpokenDurations(format: { seconds, _ in
            formatted.append(seconds)
            return "\(seconds)"
        })
        let length = 1_000.0
        var asked = 0
        // Ten times a second the player bar asks for elapsed (three times), remaining and the length.
        for tick in 0..<600 {
            let position = Double(tick) / 10
            for seconds in [position, position, position, length - position.rounded(.down), length] {
                #expect(spoken.text(for: seconds) == "\(seconds.rounded(.down))")
                asked += 1
            }
        }
        #expect(asked == 3_000)
        // 60 elapsed and 60 remaining, of which one is the length itself.
        #expect(formatted.count == 120)
        #expect(Set(formatted).count == formatted.count)
    }

    @Test func anotherLocaleIsSpokenInItsOwnWords() {
        var locale = Locale(identifier: "en_US")
        let spoken = SpokenDurations(locale: { locale }, format: { seconds, locale in "\(seconds) \(locale.identifier)" })
        #expect(spoken.text(for: 5) == "5.0 en_US")
        locale = Locale(identifier: "de_DE")
        #expect(spoken.text(for: 5) == "5.0 de_DE")
    }
}
