import AVCore
import Testing

@Suite struct SummaryFormatTests {
    @Test func theFormatGoesWithTheTagAndIsGeneralWithoutOne() {
        #expect(SummaryFormat.allCases.count == 11)
        #expect(SummaryFormat(tag: "voice-note") == .voiceNote && SummaryFormat(tag: "meeting") == .meeting)
        #expect(SummaryFormat(tag: nil) == .other && SummaryFormat(tag: "") == .other && SummaryFormat(tag: "newer") == .other)
    }

    @Test func everyEntryCanBeSavedAndReadBack() {
        for format in SummaryFormat.allCases {
            #expect((4...5).contains(format.parts.count) && Set(format.parts.map(\.key)).count == format.parts.count)
            for part in format.parts {
                let names = [part.text.name, part.detail?.name].compactMap(\.self) + part.facts.map(\.rawValue)
                #expect(Set(names).count == names.count, "\(part.key)")
                // An entry of the app has one place for a fact that is neither `owner` nor `due`.
                #expect(part.facts.filter { $0 != .owner && $0 != .due }.count <= 1, "\(part.key)")
            }
        }
    }

    @Test func whatAnEarlierSummaryOfThisAppHas() {
        #expect(SummaryFormat.other.parts.map(\.key) == ["key_points", "outcomes_and_takeaways", "next_steps", "open_questions"])
        #expect(SummaryFormat.other.part("next_steps")?.facts == [.owner, .due])
        #expect(SummaryFormat.other.part("key_points")?.hasSeveralTimes == true)
    }
}
