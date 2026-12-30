import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// The app is "killed" by letting a call hang forever: from there on the first
/// queue does nothing, and a second one starts on what is on disk.
@Suite(.timeLimit(.minutes(1))) struct RelaunchTests {
    private func expectWholeTranscript(_ world: World) async throws {
        #expect(try await world.library.transcript(for: World.id)?.wordTexts == world.words.map(\.text))
        #expect(await world.library.status(World.id) == .completed)
        #expect(world.jobFolders.isEmpty)
    }

    @Test func afterEnqueue() async throws {
        let world = try World()
        try await world.add()
        let first = await world.launch(active: false)
        try await first.enqueue(World.id, request: World.request)
        #expect(world.jobFolders.count == 1)
        #expect(await world.library.status(World.id) == .pending)
        #expect(await world.library.records[World.id]?.transcriptionRequest == World.request)

        let second = await world.launch()
        await second.resumePending()
        try await second.wait(for: .completed)
        try await expectWholeTranscript(world)
    }

    @Test(arguments: [0, 1, 2]) func duringAWindow(killedIn window: Int) async throws {
        let world = try World()
        try await world.add()
        let first = await world.launch { $0.behaviours = [window: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: World.request)
        let before = world.engine
        try await eventually("window \(window) runs") { await before.offsets.count == window + 1 }
        #expect(world.windowFiles == window)
        let finished = await before.offsets.prefix(window)

        let second = await world.launch()
        await second.resumePending()
        try await second.wait(for: .completed)
        let resumed = await world.engine.offsets
        #expect(resumed.count == 3 - window)
        #expect(Set(resumed).isDisjoint(with: finished))
        try await expectWholeTranscript(world)
    }

    @Test(arguments: [false, true]) func aroundTheSave(alreadySaved: Bool) async throws {
        let world = try World()
        try await world.add()
        await world.library.setSaveBehaviour(alreadySaved ? .hangAfterSaving : .hangBeforeSaving)
        let first = await world.launch()
        try await first.enqueue(World.id, request: World.request)
        let before = world.engine
        try await eventually("everything is transcribed") {
            await world.library.saveCalls == 1
        }
        #expect(await world.library.saves.count == (alreadySaved ? 1 : 0))
        #expect(world.jobFolders.count == 1)
        #expect(await before.offsets.count == 3)

        await world.library.setSaveBehaviour(.normal)
        // Not even an installed model is needed for what is left.
        let second = await world.launch { $0.available = .needsSetup }
        await second.resumePending()
        try await second.wait(for: .completed)
        #expect(await world.engine.offsets.isEmpty)
        #expect(await world.library.saves.count == 1)
        try await expectWholeTranscript(world)
    }

    enum Change: CaseIterable, Sendable { case audio, engine, revision, rules }

    @Test(arguments: Change.allCases) func aCheckpointIsNeverMixed(change: Change) async throws {
        let world = try World()
        try await world.add()
        let first = await world.launch { $0.behaviours = [2: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: World.request)
        let before = world.engine
        try await eventually("two windows are done") { await before.offsets.count == 3 }

        world.words = world.words.map { SpokenWord(start: $0.start, end: $0.end, text: "new" + $0.text) }
        let second = await world.launch { if change == .revision { $0.revision = "rev-2" } }
        switch change {
        case .audio:
            try Data("other".utf8).write(to: world.library.file(World.id))
            await second.resumePending()
        case .engine:
            try await second.enqueue(World.id, request: TranscriptionRequest(engine: .appleSpeech))
        case .revision:
            await second.resumePending()
        case .rules:
            // Made by a version of the app with other windows, or that gave the engine other sound.
            for file in FileManager.default.enumerator(at: world.root, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL })
            where file.lastPathComponent.hasPrefix("window-") {
                let text = try String(contentsOf: file, encoding: .utf8)
                #expect(text.contains("\"layout\":2"))
                try Data(text.replacing("\"layout\":2", with: "\"layout\":1").utf8).write(to: file)
            }
            await second.resumePending()
        }
        try await second.wait(for: .completed)
        let used = change == .engine ? world.other : world.engine
        #expect(await used.offsets.count == 3)
        try await expectWholeTranscript(world)
    }

    @Test func resumeTakesOnlyWhatCanBeTranscribed() async throws {
        let world = try World(seconds: 10)
        let pending = RecordingID("a"), withoutRequest = RecordingID("b"), audioOnly = RecordingID("c"), done = RecordingID("d"), failed = RecordingID("e")
        try await world.add(pending) { $0.transcription = .pending; $0.transcriptionRequest = World.request }
        try await world.add(withoutRequest) { $0.transcription = .pending }
        try await world.add(audioOnly) { $0.transcription = .pending; $0.transcriptionRequest = World.request; $0.audioOnly = true }
        try await world.add(done) { $0.transcription = .completed }
        try await world.add(failed) { $0.transcriptionRequest = World.request }
        let queue = await world.launch()
        await queue.resumePending()
        await queue.resumePending()
        try await queue.wait(for: .completed, pending)
        for id in [withoutRequest, audioOnly, done, failed] { #expect(await queue.jobState(for: id) == nil) }
        #expect(await world.library.saves.count == 1)
        #expect(await world.library.status(withoutRequest) == .pending)
        #expect(await world.library.status(failed) == .failed(code: "NONE", message: nil))
    }

    @Test func aRecordingDeletedInTheMeantimeIsForgotten() async throws {
        let world = try World()
        try await world.add()
        let first = await world.launch(active: false)
        try await first.enqueue(World.id, request: World.request)
        await world.library.remove(World.id)
        let second = await world.launch()
        await second.resumePending()
        #expect(world.jobFolders.isEmpty)
        #expect(await second.jobState(for: World.id) == nil)
    }

    @Test func aFailureTheLibraryNeverHeardOfIsToldAndNotRunAgain() async throws {
        let world = try World()
        try await world.add { $0.transcription = .pending; $0.transcriptionRequest = World.request }
        var record = JobRecord(id: UUID(), recordingID: World.id, request: World.request, sequence: 1)
        record.outcome = .failed(code: "CANCELLED", message: nil)
        let store = JobStore(root: world.directories.transcriptionJobs)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        try store.create(record)
        let queue = await world.launch()
        await queue.resumePending()
        #expect(await world.library.status(World.id) == .failed(code: "CANCELLED", message: nil))
        #expect(world.jobFolders.isEmpty)
        #expect(world.log.events.isEmpty)
    }

    @Test func aDamagedJobFileFallsBackToTheLibrary() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let first = await world.launch(active: false)
        try await first.enqueue(World.id, request: World.request)
        try Data("{".utf8).write(to: try #require(world.jobFolders.first).appendingPathComponent("job.json"))
        let second = await world.launch()
        await second.resumePending()
        try await second.wait(for: .completed)
        try await expectWholeTranscript(world)
    }

    @Test func aWindowThatKeepsEndingTheAppIsGivenUp() async throws {
        let world = try World()
        try await world.add { $0.transcription = .pending; $0.transcriptionRequest = World.request }
        for _ in 0..<TranscriptionQueue.maximumStarts {
            let queue = await world.launch { $0.behaviours = [0: .hangIgnoringCancel] }
            await queue.resumePending()
            let engine = world.engine
            try await eventually("the window runs") { await engine.offsets.count == 1 }
        }
        let last = await world.launch()
        await last.resumePending()
        try await last.waitForFailure(TranscriptionFailureCode.repeatedlyInterrupted)
        #expect(await world.engine.offsets.isEmpty)
        try await eventually("the gate is free") { await world.gate.holder == nil }
    }

    @Test func aMissingModelIsNotCountedAsACrash() async throws {
        for whileLoading in [true, false] {
            let world = try World(seconds: 10)
            try await world.add { $0.transcription = .pending; $0.transcriptionRequest = World.request }
            for _ in 0...TranscriptionQueue.maximumStarts {
                let queue = await world.launch {
                    if whileLoading { $0.prepareError = .modelNotInstalled } else { $0.behaviours = [0: .modelGone] }
                }
                await queue.resumePending()
                try await queue.wait(for: .waiting(.needsModelSetup))
            }
            let last = await world.launch()
            await last.resumePending()
            try await last.wait(for: .completed)
        }
    }

    /// Leaving the app before anything was tried says nothing about the crashes
    /// of earlier launches.
    @Test func aPauseBeforeTheStartKeepsTheCount() async throws {
        let world = try World(seconds: 10)
        try await world.add { $0.transcription = .pending; $0.transcriptionRequest = World.request }
        for _ in 0..<TranscriptionQueue.maximumStarts {
            let queue = await world.launch { $0.behaviours = [0: .hangIgnoringCancel] }
            await queue.resumePending()
            let engine = world.engine
            try await eventually("the window runs") { await engine.offsets.count == 1 }
        }
        let paused = await world.launch()
        await world.engine.configure { $0.beforeIdentity = { await world.desk.setAppActive(false) } }
        await paused.resumePending()
        try await paused.wait(for: .waiting(.appNotActive))
        let last = await world.launch()
        await last.resumePending()
        try await last.waitForFailure(TranscriptionFailureCode.repeatedlyInterrupted)
    }

    @Test(arguments: [false, true]) func aCancelledJobTheLibraryDidNotHearOfStaysCancelled(toldLater: Bool) async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let first = await world.launch(active: false)
        try await first.enqueue(World.id, request: World.request)
        await world.library.setRefusesFailures(true)
        await first.cancel(World.id)
        #expect(await world.library.status(World.id) == .pending)
        if toldLater { await world.library.setRefusesFailures(false) }
        await first.resumePending()
        #expect(world.jobFolders.count == (toldLater ? 0 : 1))
        guard case .failed(TranscriptionFailureCode.cancelled, _)? = await first.jobState(for: World.id) else {
            Issue.record("the job came back")
            return
        }

        await world.library.setRefusesFailures(false)
        let second = await world.launch()
        await second.resumePending()
        guard case .failed(TranscriptionFailureCode.cancelled, _)? = await world.library.status(World.id) else {
            Issue.record("not cancelled in the library")
            return
        }
        #expect(world.jobFolders.isEmpty)
        #expect(world.log.events.isEmpty)
    }

    @Test func theEndOfADeletedRecordingLeavesNoJobFile() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let first = await world.launch(active: false)
        try await first.enqueue(World.id, request: World.request)
        await world.library.setRefusesFailures(true)
        await first.cancel(World.id)
        await world.library.remove(World.id)
        #expect(world.jobFolders.count == 1)
        let second = await world.launch()
        await second.resumePending()
        #expect(world.jobFolders.isEmpty)
    }

    @Test func askingAgainReplacesACancelledJobTheLibraryDidNotHearOf() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: World.request)
        await world.library.setRefusesFailures(true)
        await queue.cancel(World.id)
        await world.library.setRefusesFailures(false)
        try await queue.enqueue(World.id, request: World.request)
        #expect(world.jobFolders.count == 1)
        await queue.resumePending()
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        try await expectWholeTranscript(world)
    }

    @Test func aCancellationThatCannotBeStoredAnywhereSaysSo() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: World.request)
        await world.library.setRefusesFailures(true)
        // The job file cannot be written once its folder is a file.
        let folder = try #require(world.jobFolders.first)
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        await queue.cancel(World.id)
        guard case .failed(TranscriptionFailureCode.cancelled, let message?)? = await queue.jobState(for: World.id) else {
            Issue.record("not cancelled")
            return
        }
        #expect(message.contains("could not be saved"))
        await queue.resumePending()
        guard case .failed? = await queue.jobState(for: World.id) else {
            Issue.record("the job came back")
            return
        }
    }
}
