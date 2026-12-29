import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct RecordTagTests {
    @Test func theChoiceGoesIntoTheNextRecordingAndNoFurther() async {
        let bench = RecordBench()
        await bench.follow()
        #expect(bench.model.tag == nil)
        await bench.model.chooseTag("meeting", for: bench.model.tagSession)
        #expect(bench.model.tag == "meeting")

        await bench.model.startTapped()
        #expect(await bench.recorder.startOptions.last?.tag == "meeting")
        #expect(bench.model.tag == "meeting")
        await bench.model.stop()
        #expect(bench.model.tag == nil)

        await bench.model.startTapped()
        #expect(await bench.recorder.startOptions.last?.tag == nil)
        await bench.model.chooseTag("call", for: bench.model.tagSession)
        await bench.model.discard()
        #expect(bench.model.tag == nil)
    }

    @Test func aFailedOrCancelledStartKeepsTheChoice() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.model.chooseTag("lecture", for: bench.model.tagSession)
        await bench.recorder.fail(start: .noAudio)
        await bench.model.startTapped()
        #expect(bench.model.display.controls == .start)
        #expect(bench.model.tag == "lecture")

        let cancelled = RecordBench()
        await cancelled.follow()
        await cancelled.model.chooseTag("lecture", for: cancelled.model.tagSession)
        await cancelled.recorder.holdStart()
        let start = Task { await cancelled.model.startTapped() }
        #expect(await eventually { await cancelled.recorder.status().phase == .starting })
        await cancelled.recorder.fail(commands: .superseded)
        await cancelled.model.cancelStart()
        await cancelled.recorder.fail(commands: nil)
        await cancelled.recorder.release()
        await start.value
        #expect(cancelled.model.tag == "lecture")
    }

    @Test func aStartFromOutsideUsesTheChoiceOnTheScreen() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.model.chooseTag("voice-note", for: bench.model.tagSession)
        _ = await bench.model.startFromOutside(audioOnly: true)
        #expect(await bench.recorder.startOptions.last?.tag == "voice-note")
    }

    @Test func whileRecordingTheRecordersTagIsShownAndChanged() async {
        let bench = await RecordBench.recording()
        await bench.model.chooseTag("interview", for: bench.model.tagSession)
        #expect(await bench.recorder.status().tag == "interview")
        #expect(bench.model.tag == "interview")

        await bench.model.togglePause()
        await bench.model.chooseTag(nil, for: bench.model.tagSession)
        #expect(await bench.recorder.status().tag == nil)
        #expect(bench.model.tag == nil)

        // Somebody else's change, or a tag that came back with a recording.
        var status = await bench.recorder.status()
        status.tag = "music"
        await bench.recorder.set(status)
        #expect(await eventually { bench.model.tag == "music" })
    }

    @Test func nothingIsChosenWhileTheMicrophoneOpens() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.model.chooseTag("meeting", for: bench.model.tagSession)
        await bench.recorder.holdStart()
        let start = Task { await bench.model.startTapped() }
        #expect(await eventually { await bench.recorder.calls == ["start"] })
        #expect(bench.model.tag == "meeting")
        await bench.model.chooseTag("call", for: bench.model.tagSession)
        #expect(bench.model.tag == "meeting")
        await bench.recorder.release()
        await start.value
    }

    /// The recorder is saving already and the screen has not heard of it, or the menu was
    /// still open: the saved recording gets the tag from the library.
    @Test func aTagChosenWhileTheRecordingIsSavedIsNotLost() async throws {
        let library = LibraryDouble()
        let bench = RecordBench(library: library)
        await bench.follow()
        await bench.model.startTapped()
        let session = await bench.recorder.status().sessionID!
        try bench.leaveCapture(session)
        await bench.recorder.holdStop()
        let stop = Task { await bench.model.stop() }
        #expect(await eventually { await bench.recorder.calls.contains("stop") })

        await bench.model.chooseTag("call", for: bench.model.tagSession)
        #expect(await library.calls.isEmpty, "there is no recording yet")

        let saved = RecordingID("20261225_120000")
        await library.set(items: [sample(saved.rawValue)])
        await library.set(savedFrom: session, saved)
        await library.send(.added(saved))
        await bench.recorder.release()
        await stop.value
        #expect(await eventually { await library.calls == ["tag \(saved) call"] })
        #expect(bench.model.tagProblem == nil)
        #expect(await eventually { bench.preferences.lateTags.isEmpty })
        #expect(bench.model.tag == nil, "the next recording starts without one")
    }

    @Test func aTagThatCannotBeGivenToTheSavedRecordingIsSaidPlainly() async {
        let library = LibraryDouble([sample("a")])
        let bench = RecordBench(library: library)
        await bench.follow()
        await bench.model.startTapped()
        let session = await bench.recorder.status().sessionID!
        await library.set(savedFrom: session, RecordingID("a"))
        await library.set(tagFailure: .writeFailed("The library could not be written."))
        await bench.recorder.refusesTags()

        await bench.model.chooseTag("call", for: bench.model.tagSession)
        #expect(await eventually { bench.model.tagProblem?.detail == "The library could not be written." })
        #expect(bench.model.tagProblem?.title == "The tag was not saved")
        #expect(bench.preferences.lateTags.isEmpty)
        bench.model.dismissTagProblem()
        #expect(bench.model.tagProblem == nil)
    }

    /// Not queued for later: the recording goes on, and the choice can be made again.
    @Test func aTagTheRecorderCannotWriteIsSaidPlainly() async {
        let bench = await RecordBench.recording()
        await bench.recorder.failsTags("There is not enough free storage.")
        await bench.model.chooseTag("call", for: bench.model.tagSession)
        #expect(bench.model.tagProblem?.title == "The tag was not changed")
        #expect(bench.model.tagProblem?.detail.contains("not enough free storage") == true)
        #expect(bench.model.tag == nil && bench.model.display.controls == .session)
        #expect(bench.preferences.lateTags.isEmpty)
    }

    /// The menu was opened during a recording that has ended when the choice arrives.
    @Test(arguments: [true, false]) func aChoiceForARecordingThatIsOverNeverReachesTheNext(isNextOpen: Bool) async throws {
        let library = LibraryDouble([sample("a")])
        let bench = RecordBench(library: library)
        await bench.follow()
        await bench.model.startTapped()
        let session = try #require(bench.model.tagSession)
        await library.set(savedFrom: session, RecordingID("a"))
        await bench.model.stop()
        if isNextOpen { await bench.model.startTapped() }

        await bench.model.chooseTag("call", for: session)
        #expect(await eventually { await library.calls == ["tag a call"] })
        #expect(bench.model.tag == nil)
        #expect(await bench.recorder.status().tag == nil)
    }

    /// The save failed and the app was closed. The next run recovers the recording.
    @Test func aLateTagOutlivesTheAppUntilTheRecordingIsRecovered() async throws {
        let library = LibraryDouble()
        let bench = RecordBench(library: library)
        let session = CaptureSessionID()
        try bench.leaveCapture(session)
        bench.preferences.lateTags = [session.rawValue: "call"]
        await bench.follow()
        #expect(await library.calls.isEmpty)
        #expect(bench.preferences.lateTags.count == 1)

        await library.set(items: [sample("a")])
        await library.set(savedFrom: session, RecordingID("a"))
        #expect(await eventually {
            await library.send(.added(RecordingID("a")))
            return await library.calls == ["tag a call"]
        })
        #expect(await eventually { bench.preferences.lateTags.isEmpty })
    }

    @Test func aLateTagGoesWithTheDiscardedCapture() async throws {
        let library = LibraryDouble()
        let bench = RecordBench(library: library)
        await bench.follow()
        let (kept, gone) = (CaptureSessionID(), CaptureSessionID())
        try bench.leaveCapture(kept)
        await bench.model.chooseTag("call", for: kept)
        #expect(bench.preferences.lateTags == [kept.rawValue: "call"])
        // Its folder was removed before anybody could be told.
        await bench.model.chooseTag("call", for: gone)
        #expect(await eventually { bench.preferences.lateTags == [kept.rawValue: "call"] })
        bench.recorder.events.send(.discarded(kept))
        #expect(await eventually { bench.preferences.lateTags.isEmpty })
    }
}
