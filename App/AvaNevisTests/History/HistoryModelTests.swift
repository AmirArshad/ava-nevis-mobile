import AVCore
import Foundation
import Observation
import Synchronization
import Testing
@testable import AvaNevis

@MainActor @Suite struct HistoryModelTests {
    private func running(_ library: LibraryDouble, _ jobs: TranscriptionDouble, _ body: (HistoryModel) async throws -> Void) async rethrows {
        let model = HistoryModel(library: library, transcription: jobs)
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.phase != .loading })
        try await body(model)
    }

    @Test(arguments: [
        TranscriptionJobState.waiting(.queued), .waiting(.appNotActive), .waiting(.needsModelSetup), .waiting(.deviceBusy),
        .preparing, .running(fraction: 0.4),
    ])
    func aLiveJobIsShownOnItsRecording(state: TranscriptionJobState) async {
        let library = LibraryDouble([sample("a"), sample("b")])
        let jobs = TranscriptionDouble()
        await jobs.set(state, for: RecordingID("a"))
        await running(library, jobs) { model in
            #expect(model.rows.map(\.job) == [state, nil])
            #expect(model.rows[0].transcriptionAction == nil)
        }
    }

    @Test func aFinishedJobLeavesTheWordToTheLibrary() {
        let done = sample("a", status: .completed)
        let failed = sample("a", status: .failed(code: "X", message: "Stored"))
        #expect(HistoryRow(recording: done, job: .completed).job == nil)
        #expect(HistoryRow(recording: failed, job: .failed(code: "X", message: "Live")).job == nil)
        // The library has not caught up yet.
        #expect(HistoryRow(recording: sample("a"), job: .failed(code: "X", message: "Live")).job == .failed(code: "X", message: "Live"))
    }

    @Test func whatCanBeStartedByHand() {
        func action(_ recording: Recording, _ job: TranscriptionJobState? = nil) -> HistoryRow.TranscriptionAction? {
            HistoryRow(recording: recording, job: job).transcriptionAction
        }
        #expect(action(sample("a")) == .transcribe)
        #expect(action(sample("a", status: .completed)) == .again)
        #expect(action(sample("a", status: .completed), .running(fraction: 0.2)) == nil)
        #expect(action(sample("a", status: .failed(code: "X", message: nil))) == .retry)
        #expect(action(sample("a", status: .failed(code: TranscriptionStatus.audioOnlyCode, message: nil), audioOnly: true)) == .transcribe)
        #expect(action(sample("a", status: .failed(code: "X", message: nil)), .running(fraction: 0)) == nil)
    }

    @Test func updatesOfBothStreamsArrive() async {
        let library = LibraryDouble([sample("a", title: "Old")])
        let jobs = TranscriptionDouble()
        await running(library, jobs) { model in
            await jobs.set(.running(fraction: 0.5), for: RecordingID("a"))
            #expect(await eventually { model.rows.first?.job == .running(fraction: 0.5) })

            await library.set(items: [sample("a", title: "New", status: .completed)])
            await library.send(.updated(RecordingID("a")))
            await jobs.set(.completed, for: RecordingID("a"))
            #expect(await eventually { model.rows.first?.recording.title == "New" && model.rows.first?.job == nil })

            await library.set(items: [sample("b"), sample("a")])
            await library.send(.added(RecordingID("b")))
            #expect(await eventually { model.rows.map(\.id.rawValue) == ["b", "a"] })

            await library.set(items: [sample("b")])
            await library.send(.deleted(RecordingID("a")))
            #expect(await eventually { model.rows.map(\.id.rawValue) == ["b"] })
        }
    }

    @Test func aListThatWasCoveredForgetsJobsThatEndedMeanwhile() async {
        let library = LibraryDouble([sample("a")])
        let jobs = TranscriptionDouble()
        await jobs.set(.running(fraction: 0.4), for: RecordingID("a"))
        let model = HistoryModel(library: library, transcription: jobs)
        let first = Task { await model.run() }
        #expect(await eventually { model.rows.first?.job == .running(fraction: 0.4) })
        first.cancel()
        await first.value

        await library.set(items: [sample("a", status: .completed)])
        await jobs.set(.completed, for: RecordingID("a"))
        let second = Task { await model.run() }
        defer { second.cancel() }
        #expect(await eventually { model.rows.first?.recording.transcription == .completed && model.rows.first?.job == nil })
    }

    @Test func theListIsReadOnceWhenItAppears() async {
        let library = LibraryDouble([sample("a")])
        await running(library, TranscriptionDouble()) { model in
            #expect(model.phase == .ready)
            #expect(await library.listReads == 1)
        }
    }

    @Test func eachRowOfAMixedListGetsItsOwnJob() async {
        let library = LibraryDouble([
            sample("live"), sample("none"), sample("failed"), sample("done", status: .completed),
            sample("stored", status: .failed(code: "X", message: "Stored")), sample("late", status: .completed),
        ])
        let jobs = TranscriptionDouble()
        await jobs.set(.running(fraction: 0.4), for: RecordingID("live"))
        await jobs.set(.failed(code: "Y", message: "Live"), for: RecordingID("failed"))
        await jobs.set(.completed, for: RecordingID("done"))
        await jobs.set(.failed(code: "X", message: "Stored"), for: RecordingID("stored"))
        await jobs.set(.waiting(.queued), for: RecordingID("late"))
        await jobs.set(.preparing, for: RecordingID("not listed"))
        await running(library, jobs) { model in
            #expect(model.rows.map(\.job) == [
                .running(fraction: 0.4), nil, .failed(code: "Y", message: "Live"), nil, nil, .waiting(.queued),
            ])
            // Listed later: the queue is asked again, and what it said about it before is not kept.
            await library.set(items: [sample("not listed"), sample("live")])
            await model.reload()
            #expect(model.rows.map(\.job) == [.preparing, .running(fraction: 0.4)])
        }
    }

    @Test func anUpdateThatComesWhileTheJobsAreReadIsKept() async {
        let library = LibraryDouble([sample("a")])
        let jobs = TranscriptionDouble()
        await running(library, jobs) { model in
            #expect(await eventually { await library.purges == 1 })
            await library.set(items: [sample("b"), sample("a")])
            await jobs.holdStates()
            let reload = Task { await model.reload() }
            #expect(await eventually { await jobs.isHolding })
            await jobs.set(.running(fraction: 0.7), for: RecordingID("b"))
            // Seen by the list before the old answer, which knows no job for it.
            model.apply(TranscriptionJobUpdate(recordingID: RecordingID("b"), engine: .parakeetV3, state: .running(fraction: 0.7)))
            await jobs.releaseStates()
            await reload.value
            #expect(model.rows.map(\.job) == [.running(fraction: 0.7), nil])
        }
    }

    @Test func openingHistoryAsksEverythingOnce() async {
        let library = LibraryDouble((0..<500).map { sample("r\($0)") })
        await library.set(entries: [deletedSample("x")])
        let jobs = TranscriptionDouble()
        await running(library, jobs) { model in
            #expect(await eventually { model.deletedCount == 1 })
            #expect(await eventually { await library.purges == 1 })
            #expect(await library.listReads == 1)
            #expect(await jobs.stateReads == 1)
            #expect(await library.deletedReads == 1)
            // By the time a change is heard, the first value of the stream has been too.
            await library.set(items: [sample("new")])
            await library.send(.added(RecordingID("new")))
            #expect(await eventually { model.contains(RecordingID("new")) })
            #expect(await library.listReads == 2)
            #expect(await jobs.stateReads == 2)
            #expect(await library.deletedReads == 1)
            await model.apply(.reloaded)
            #expect(await library.listReads == 3)
            #expect(await jobs.stateReads == 3)
            #expect(await library.deletedReads == 2)
        }
    }

    @Test func aLibraryThatCannotBeReadSaysWhyAndRecovers() async {
        let library = LibraryDouble([sample("a")])
        await library.set(failure: .writeFailed("No access"))
        await running(library, TranscriptionDouble()) { model in
            #expect(model.phase == .failed("No access"))
            await library.set(failure: nil)
            await model.reload()
            #expect(model.phase == .ready)
            #expect(model.rows.count == 1)
        }
    }

    private func loaded(_ library: LibraryDouble, _ jobs: TranscriptionDouble = TranscriptionDouble()) async -> HistoryModel {
        let model = HistoryModel(library: library, transcription: jobs)
        await model.reload()
        return model
    }

    /// The held read was asked before the delete, and it also brings a new recording.
    @Test(.timeLimit(.minutes(1))) func aReloadOlderThanADeleteDoesNotBringTheRowBack() async throws {
        let library = LibraryDouble([sample("a")])
        let model = await loaded(library)
        await library.set(items: [sample("b"), sample("a")])
        var held = await library.holdNextList().makeAsyncIterator()
        let older = Task { await model.reload() }
        let answer = try #require(await held.next())
        try await library.delete(RecordingID("a"))
        await model.apply(.deleted(RecordingID("a")))
        answer.resume()
        await older.value
        #expect(model.rows.map(\.id.rawValue) == ["b"])
    }

    /// Something is deleted during every read, several times in a row.
    @Test(.timeLimit(.minutes(1))) func aReloadOutlastsChangesThatKeepComing() async throws {
        let library = LibraryDouble((0..<6).map { sample("\($0)") })
        let pauses = Mutex(0)
        let model = HistoryModel(library: library, transcription: TranscriptionDouble()) { _ in pauses.withLock { $0 += 1 } }
        await model.reload()
        await library.set(items: [sample("new")] + (0..<6).map { sample("\($0)") })
        var held = await library.holdNextList().makeAsyncIterator()
        let reload = Task { await model.reload() }
        for index in 0..<6 {
            let answer = try #require(await held.next())
            try await library.delete(RecordingID("\(index)"))
            await model.apply(.deleted(RecordingID("\(index)")))
            if index < 5 { held = await library.holdNextList().makeAsyncIterator() }
            answer.resume()
        }
        await reload.value
        #expect(model.rows.map(\.id.rawValue) == ["new"])
        #expect(pauses.withLock { $0 } == 4, "the first two tries follow at once")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func anOlderReloadDoesNotUndoANewerOne(fails: Bool) async throws {
        let library = LibraryDouble([sample("a", title: "Old")])
        let model = await loaded(library)
        if fails { await library.set(failure: .writeFailed("No")) }
        var held = await library.holdNextList().makeAsyncIterator()
        let older = Task { await model.reload() }
        let answer = try #require(await held.next())
        await library.set(failure: nil)
        await library.set(items: [sample("a", title: "New")])
        await model.reload()
        answer.resume()
        await older.value
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.recording.title) == ["New"])
    }

    @Test(.timeLimit(.minutes(1))) func anUpdateOlderThanADeleteDoesNotBringTheRowBack() async throws {
        let library = LibraryDouble([sample("a")])
        let model = await loaded(library)
        var held = await library.holdNextRecording().makeAsyncIterator()
        let older = Task { await model.apply(.updated(RecordingID("a"))) }
        let answer = try #require(await held.next())
        try await library.delete(RecordingID("a"))
        await model.apply(.deleted(RecordingID("a")))
        answer.resume()
        await older.value
        #expect(model.rows.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anUpdateOlderThanAReloadDoesNotUndoIt() async throws {
        let library = LibraryDouble([sample("a", title: "Old")])
        let model = await loaded(library)
        var held = await library.holdNextRecording().makeAsyncIterator()
        let older = Task { await model.apply(.updated(RecordingID("a"))) }
        let answer = try #require(await held.next())
        await library.set(items: [sample("a", title: "New")])
        await model.reload()
        answer.resume()
        await older.value
        #expect(model.rows.map(\.recording.title) == ["New"])
    }

    @Test func anUpdateThatComesWhileTheQueueIsAskedAgainIsKept() async {
        let library = LibraryDouble([sample("a")])
        let jobs = TranscriptionDouble()
        let model = await loaded(library, jobs)
        await jobs.set(.running(fraction: 0.1), for: RecordingID("a"))
        await jobs.holdStates()
        let reload = Task { await model.reload(askingAgain: true) }
        #expect(await eventually { await jobs.isHolding })
        model.apply(TranscriptionJobUpdate(recordingID: RecordingID("a"), engine: .parakeetV3, state: .running(fraction: 0.9)))
        await jobs.releaseStates()
        await reload.value
        #expect(model.rows.map(\.job) == [.running(fraction: 0.9)])
    }

    /// An update is remembered for the reads that began before it, and no longer.
    @Test func onlyUpdatesNewerThanTheLastReadAreRemembered() async {
        let a = RecordingID("a"), b = RecordingID("b"), gone = RecordingID("gone")
        let library = LibraryDouble([sample("a"), sample("b")])
        let jobs = TranscriptionDouble()
        let model = await loaded(library, jobs)
        func update(_ id: RecordingID, _ fraction: Double) {
            model.apply(TranscriptionJobUpdate(recordingID: id, engine: .parakeetV3, state: .running(fraction: fraction)))
        }
        update(a, 0.1)
        update(gone, 0.1)
        await model.apply(.deleted(gone))
        #expect(Set(model.updated.keys) == [a])

        update(gone, 0.2)
        await jobs.holdStates()
        let reload = Task { await model.reload(askingAgain: true) }
        #expect(await eventually { await jobs.isHolding })
        update(b, 0.9)
        await jobs.releaseStates()
        await reload.value
        #expect(Set(model.updated.keys) == [b])
        #expect(model.rows.map(\.job) == [nil, .running(fraction: 0.9)], "the queue knows no job of a")
        await model.reload()
        #expect(model.updated.isEmpty)
        #expect(model.rows.map(\.job) == [nil, .running(fraction: 0.9)])
    }

    @Test func progressChangesItsRowAndAnEqualStateNothing() async {
        let model = await loaded(LibraryDouble([sample("a"), sample("b"), sample("c", status: .completed)]))
        let before = model.rows
        func writes(_ id: String, _ state: TranscriptionJobState) -> Bool {
            let changed = Mutex(false)
            withObservationTracking { _ = model.rows } onChange: { changed.withLock { $0 = true } }
            model.apply(TranscriptionJobUpdate(recordingID: RecordingID(id), engine: .parakeetV3, state: state))
            return changed.withLock { $0 }
        }
        #expect(writes("b", .running(fraction: 0.5)))
        #expect(model.rows == [before[0], HistoryRow(recording: before[1].recording, job: .running(fraction: 0.5)), before[2]])
        #expect(!writes("b", .running(fraction: 0.5)))
        // A finished job adds nothing to a finished recording.
        #expect(!writes("c", .completed))
        #expect(!writes("not listed", .preparing))
    }

    /// Counts what would be drawn again, not how long it takes: the list, and each of its rows.
    @Test func aStepOfProgressDrawsOneRowOfFiveHundredAndNotTheList() async {
        let model = await loaded(LibraryDouble((0..<500).map { sample("r\($0)") }))
        let rows = model.rows.map { HistoryModel.SearchGroup(row: $0, titleMatches: true, lines: []) }
        let listDraws = Mutex(0)
        let drawn = Mutex<[Int]>([])
        withObservationTracking {
            _ = model.shownRows.map(\.id)
            _ = model.shown(rows)
        } onChange: { listDraws.withLock { $0 += 1 } }
        for (index, row) in rows.enumerated() {
            withObservationTracking { _ = model.current(row) } onChange: { drawn.withLock { $0.append(index) } }
        }
        func step(_ index: Int, _ state: TranscriptionJobState) {
            model.apply(TranscriptionJobUpdate(recordingID: RecordingID("r\(index)"), engine: .parakeetV3, state: state))
        }
        step(250, .running(fraction: 0.1))
        step(7, .running(fraction: 0.2))
        #expect(drawn.withLock { $0 } == [250, 7])
        #expect(listDraws.withLock { $0 } == 0)
        #expect(model.current(rows[250]).job == .running(fraction: 0.1))
    }

    /// The row that was handed to the view is from before: none of it may come back. A cancelled
    /// job ends as a failed one.
    @Test(arguments: [TranscriptionStatus.completed, .failed(code: "CANCELLED", message: nil)])
    func aRowShowsNothingOfAJobThatHasEnded(outcome: TranscriptionStatus) async {
        let library = LibraryDouble([sample("a")])
        let jobs = TranscriptionDouble()
        await jobs.set(.running(fraction: 0.4), for: RecordingID("a"))
        let model = await loaded(library, jobs)
        let found = HistoryModel.SearchGroup(row: model.rows[0], titleMatches: true, lines: [])
        #expect(found.row.job == .running(fraction: 0.4))
        await library.set(items: [sample("a", status: outcome)])
        await model.apply(.updated(RecordingID("a")))
        let last: TranscriptionJobState = outcome == .completed ? .completed : .failed(code: "CANCELLED", message: nil)
        model.apply(TranscriptionJobUpdate(recordingID: RecordingID("a"), engine: .parakeetV3, state: last))
        let shown = model.current(found)
        #expect(shown.job == nil && shown.recording.transcription == outcome)
        #expect(shown.transcriptionAction == (outcome == .completed ? .again : .retry))
    }

    @Test func aRecordingThatComesBackDoesNotBringItsOldJob() async {
        let library = LibraryDouble([sample("a")])
        let model = await loaded(library)
        model.apply(TranscriptionJobUpdate(recordingID: RecordingID("a"), engine: .parakeetV3, state: .preparing))
        let found = HistoryModel.SearchGroup(row: model.rows[0], titleMatches: true, lines: [])
        await model.apply(.deleted(RecordingID("a")))
        #expect(!model.contains(RecordingID("a")))
        await model.reload()
        #expect(model.current(found).job == nil && model.rows.map(\.job) == [nil])
    }

    @Test func aSearchResultFollowsTheListAsItChangesAndIsKeptWhenItLeaves() async {
        let library = LibraryDouble([sample("a"), sample("b")])
        await library.set(hits: [SearchHit(recordingID: RecordingID("b"), position: 4, snippet: "one")])
        await running(library, TranscriptionDouble()) { model in
            await model.search("t")
            guard case .found(let groups) = model.search else { Issue.record("no result"); return }

            // Whoever drew the result hears of a change to its row.
            let heard = Mutex(false)
            withObservationTracking { _ = model.current(groups[0]) } onChange: { heard.withLock { $0 = true } }
            model.apply(TranscriptionJobUpdate(recordingID: RecordingID("b"), engine: .parakeetV3, state: .preparing))
            #expect(heard.withLock { $0 })

            // A new recording moves every place.
            await library.set(items: [sample("c"), sample("a"), sample("b", title: "Moved")])
            await model.apply(.added(RecordingID("c")))
            #expect(model.current(groups[0]).recording.title == "Moved")

            await model.apply(.deleted(RecordingID("a")))
            #expect(model.current(groups[0]).recording.title == "Moved")
            #expect(!model.contains(RecordingID("a")) && model.contains(RecordingID("c")))

            await model.apply(.deleted(RecordingID("b")))
            #expect(model.current(groups[0]) == groups[0].row, "as it was found")
            #expect(model.shown(groups).map(\.id.rawValue) == ["b"])
        }
    }

    @Test func hitsAreGroupedByRecording() async {
        let library = LibraryDouble([sample("a"), sample("b")])
        await library.set(hits: [
            SearchHit(recordingID: RecordingID("b"), position: nil, snippet: "Title"),
            SearchHit(recordingID: RecordingID("b"), position: 4, snippet: "one"),
            SearchHit(recordingID: RecordingID("gone"), position: 1, snippet: "x"),
            SearchHit(recordingID: RecordingID("a"), position: 9, snippet: "two"),
        ])
        await running(library, TranscriptionDouble()) { model in
            await model.search("t")
            guard case .found(let groups) = model.search else { Issue.record("no result"); return }
            #expect(groups.map(\.id.rawValue) == ["b", "a"])
            #expect(groups.map(\.titleMatches) == [true, false])
            #expect(groups.map { $0.lines.map(\.position) } == [[4], [9]])

            // A result follows its transcription without another search.
            model.apply(TranscriptionJobUpdate(recordingID: RecordingID("b"), engine: .parakeetV3, state: .running(fraction: 0.6)))
            #expect(model.current(groups[0]).job == .running(fraction: 0.6))
            // Also the one that stands elsewhere in the list than in the results.
            #expect(model.current(groups[1]).job == nil && model.current(groups[1]).id == RecordingID("a"))
            #expect(!model.searchLeavesOut)

            await library.set(hits: [SearchHit(recordingID: RecordingID("b"), position: 4, snippet: "one")], leavesOut: true)
            await model.search("t")
            #expect(model.searchLeavesOut)

            await library.set(failure: .writeFailed("Broken"))
            await model.search("t")
            #expect(model.search == .failed("Broken"))
            #expect(!model.searchLeavesOut)
            await model.search("  ")
            #expect(model.search == .idle)
        }
    }
}

@MainActor @Suite struct RecordingActionsTests {
    private let library = LibraryDouble([sample("a", title: "Old")])
    private let jobs = TranscriptionDouble()
    private let work = ScriptedWorkQueue()
    private func actions() -> RecordingActions { RecordingActions(library: library, transcription: jobs, work: work) }
    private func engine(_ id: EngineID, _ languages: [String] = []) -> EngineDescriptor {
        EngineDescriptor(id: id, name: id.rawValue, summary: "", languages: languages, requiredModel: nil)
    }

    @Test func renameTrimsAndSkipsWhatDidNotChange() async {
        let actions = actions()
        #expect(await actions.rename(sample("a", title: "Old"), to: " Old "))
        #expect(await library.calls.isEmpty)
        #expect(await actions.rename(sample("a", title: "Old"), to: " New "))
        #expect(await library.calls == ["rename a New"])
        #expect(actions.question == nil)
    }

    @Test func aRefusedRenameIsReported() async {
        let actions = actions()
        await library.set(failure: .invalidTitle)
        #expect(await !actions.rename(sample("a", title: "Old"), to: ""))
        guard case .problem(_, let message) = actions.question else { Issue.record("no message"); return }
        #expect(message.contains("200"))
    }

    @Test func deleteMovesTheRecordingBeforeTheQueueDropsItsJob() async {
        let log = CallLog()
        await library.set(log: log)
        await jobs.set(log: log)
        let actions = actions()
        await actions.delete(sample("a"))
        #expect(await log.calls == ["library delete a", "queue drop a"])
        #expect(await work.commands == [.recordingWasDeleted(RecordingID("a"))])
        #expect(await library.items.isEmpty)
        #expect(await library.entries.map(\.recording.id.rawValue) == ["a"])
        #expect(actions.question == nil)
    }

    @Test func deletingWhatIsAlreadyGoneIsQuiet() async {
        let actions = actions()
        await actions.delete(sample("gone"))
        #expect(await jobs.calls == ["drop gone"])
        #expect(actions.question == nil)
    }

    @Test func aFailedDeleteIsReportedAndLeavesTheJobAlone() async {
        let actions = actions()
        await library.set(failure: .writeFailed("Full"))
        await actions.delete(sample("a"))
        #expect(await jobs.calls.isEmpty)
        #expect(await work.commands.isEmpty)
        guard case .problem(_, "Full") = actions.question else { Issue.record("no message"); return }
    }

    @Test func aRecordingThatNeverStartedGoesOnWithItsEngine() async {
        let actions = actions()
        await actions.startTranscription(sample("a", request: TranscriptionRequest(engine: .appleSpeech, language: "ja")))
        #expect(await jobs.calls == ["enqueue a apple-speech"])
        #expect(await library.calls.isEmpty)
        #expect(actions.question == nil && actions.sheet == nil)
    }

    /// The language may be why it failed.
    @Test func aRetryOffersAnotherLanguage() async {
        let actions = actions()
        let recording = sample("a", status: .failed(code: "X", message: nil), request: TranscriptionRequest(engine: .appleSpeech, language: "ja"))
        await actions.startTranscription(recording)
        #expect(actions.sheet == .transcribeAgain(recording))
        #expect(await jobs.calls.isEmpty)
    }

    @Test func audioOnlyAsksForTheLanguageFirst() async {
        let actions = actions()
        let recording = sample("a", status: .failed(code: TranscriptionStatus.audioOnlyCode, message: nil), audioOnly: true)
        await actions.startTranscription(recording)
        #expect(actions.sheet == .transcribeAgain(recording))
        #expect(await jobs.calls.isEmpty)
    }

    @Test func leavingTheSheetQueuesNothing() async {
        let actions = actions()
        await actions.startTranscription(sample("a"))
        actions.sheet = nil
        await actions.sheetClosed()
        #expect(await jobs.calls.isEmpty)
    }

    @Test func aRefusedTranscriptionLeavesAudioOnlyAsItWas() async {
        let actions = actions()
        let recording = sample("a", status: .failed(code: TranscriptionStatus.audioOnlyCode, message: nil), audioOnly: true)
        await jobs.set(failure: .engineFailed("No space"))
        await actions.transcribe(recording, TranscriptionRequest(engine: .parakeetV3))
        #expect(await library.calls == ["pending a parakeet-v3", "failed a \(TranscriptionStatus.audioOnlyCode)"])
        guard case .problem(_, "No space") = actions.question else { Issue.record("no message"); return }
    }
}
