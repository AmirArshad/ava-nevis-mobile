import AVCore
import Foundation
import Testing
@testable import AvaNevis

private func tagged(_ id: String, _ tag: String?) -> Recording {
    var recording = sample(id)
    recording.tag = tag
    return recording
}

@MainActor @Suite struct TagFilterTests {
    @Test func theFilterNarrowsTheListAndTheSearchResults() async {
        let library = LibraryDouble([tagged("a", "meeting"), tagged("b", nil), tagged("c", "call")])
        await library.set(hits: ["a", "b", "c"].map { SearchHit(recordingID: RecordingID($0), position: 1, snippet: "x") })
        let model = HistoryModel(library: library, transcription: TranscriptionDouble())
        await model.reload()
        await model.search("x")
        guard case .found(let groups) = model.search else { Issue.record("no results"); return }

        #expect(model.tagFilter == .all)
        #expect(model.shownRows.map(\.id.rawValue) == ["a", "b", "c"])
        model.tagFilter = .tagged("meeting")
        #expect(model.shownRows.map(\.id.rawValue) == ["a"])
        #expect(model.shown(groups).map(\.id.rawValue) == ["a"])
        model.tagFilter = .untagged
        #expect(model.shownRows.map(\.id.rawValue) == ["b"])
        #expect(model.shown(groups).map(\.id.rawValue) == ["b"])
        model.tagFilter = .tagged("music")
        #expect(model.shownRows.isEmpty)
        #expect(model.shown(groups).isEmpty)
        #expect(model.rows.count == 3, "nothing is gone, only not shown")
    }

    @Test func aChangedTagMovesARecordingInAndOut() async {
        let library = LibraryDouble([tagged("a", "meeting")])
        let model = HistoryModel(library: library, transcription: TranscriptionDouble())
        await model.reload()
        model.tagFilter = .tagged("meeting")
        await library.set(items: [tagged("a", "call")])
        await model.apply(.updated(RecordingID("a")))
        #expect(model.shownRows.isEmpty)
    }
}

@MainActor @Suite struct TagChangeTests {
    @Test func aChosenTagIsStoredAndTheSameOneIsNot() async {
        let library = LibraryDouble([tagged("a", nil)])
        let actions = RecordingActions(library: library, transcription: TranscriptionDouble())
        // Also a tag of the desktop that this app does not know, which shows as none.
        await actions.setTag(nil, for: tagged("a", nil))
        #expect(await library.calls.isEmpty)
        await actions.setTag("meeting", for: tagged("a", nil))
        #expect(await library.calls == ["tag a meeting"])
        #expect(actions.question == nil)
    }

    @Test func aTagThatCannotBeSavedLeavesTheOldOneAndSaysWhy() async {
        let library = LibraryDouble([tagged("a", "call")])
        await library.set(tagFailure: .writeFailed("The library could not be written."))
        let actions = RecordingActions(library: library, transcription: TranscriptionDouble())
        await actions.setTag("meeting", for: tagged("a", "call"))
        #expect(actions.question == .problem(title: "The tag was not saved", message: "The library could not be written."))
        let kept = try? await library.recording(RecordingID("a"))
        #expect(kept?.tag == "call")
    }

    @Test func theWordsAreTheDesktopsAndAnUnknownSlugIsNoTag() {
        #expect(TagWording.label("call") == "Phone / Support Call")
        #expect(TagWording.label("sermon") == nil)
        #expect(TagWording.label(nil) == nil)
        #expect(TagFilter.all.label == "All tags")
        #expect(TagFilter.untagged.label == "No tag")
        #expect(TagFilter.tagged("voice-note").label == "Voice Note")
    }
}
