import AVCore
import Testing
@testable import AvaNevis

@MainActor @Suite struct TimelineVersionTests {
    private func timeline(_ text: String) -> ReadingTimeline {
        ReadingTimeline(segments: [TranscriptSegment(start: 0, end: 5, text: text)], gaps: [], markers: [2])
    }

    /// A page compares versions. The words are compared only where that is asked for.
    @Test func everyTimelineThatIsMadeHasAVersionOfItsOwn() {
        let one = timeline("Same"), again = timeline("Same")
        #expect(one == again && one.hashValue == again.hashValue)
        #expect(one.version != again.version && one.versioned != again.versioned)
        let copy = one
        #expect(copy.versioned == one.versioned)
        #expect(one != timeline("Other"))
    }

    @Test func aPageKeepsItsVersionUntilWhatItShowsChanges() async {
        let id = RecordingID("a")
        let library = LibraryDouble([sample("a", status: .completed)])
        func set(_ text: String) async {
            await library.set(Transcript(segments: [TranscriptSegment(start: 0, end: 5, text: text)], language: "en",
                                         duration: 5, engineRun: HistoryFixture.run), for: id)
        }
        await set("One")
        let page = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble())
        await page.load()
        let first = page.timeline.version
        await page.load()
        #expect(page.timeline.version == first)
        await set("Two")
        await page.load()
        #expect(page.timeline.version != first && page.timeline.lines.map(\.text) == ["Two"])
    }
}
