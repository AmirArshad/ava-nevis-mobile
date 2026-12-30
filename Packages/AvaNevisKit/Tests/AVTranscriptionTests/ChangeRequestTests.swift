import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// Another language for a recording that has not started.
@Suite(.timeLimit(.minutes(1))) struct ChangeRequestTests {
    private let english = TranscriptionRequest(engine: .parakeetV3, language: "en")
    private let german = TranscriptionRequest(engine: .appleSpeech, language: "de")

    private func pending(_ world: World, _ id: RecordingID = World.id, date: Double = 1_000) async throws {
        try await world.add(id) {
            $0.transcription = .pending
            $0.date = Date(timeIntervalSince1970: date)
        }
    }

    @Test func aRecordingThatWaitsForADownloadTakesAnotherLanguage() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: english)
        try await queue.wait(for: .waiting(.needsModelSetup))

        #expect(try await queue.change(World.id, to: german))
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["de"])
        #expect(await world.engine.offsets.isEmpty)
        #expect(world.jobFolders.isEmpty)
    }

    @Test func alsoAfterARelaunch() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let first = await world.launch { $0.available = .needsSetup }
        try await first.enqueue(World.id, request: english)
        try await first.wait(for: .waiting(.needsModelSetup))

        let queue = await world.launch(active: false) { $0.available = .needsSetup }
        #expect(try await queue.change(World.id, to: german))
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == german)
        #expect(world.jobFolders.count == 1)
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["de"])
    }

    @Test func notOnceItHasStarted() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.behaviours = [0: .hangIgnoringCancel] }
        try await queue.enqueue(World.id, request: english)
        try await eventually("the window is being heard") { await world.engine.hangingCalls == 1 }

        #expect(try await queue.change(World.id, to: german) == false)
        #expect(try await queue.change(World.id, to: english), "it runs with just this")
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == english)
        await world.engine.endHangs()
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["en"])
        #expect(try await queue.change(World.id, to: german) == false)
    }

    @Test func notWhileAPartOfItIsDone() async throws {
        let world = try World()
        try await pending(world)
        let first = await world.launch { $0.behaviours = [1: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: english)
        try await eventually("the second window is being heard") { await world.engine.hangingCalls == 1 }

        let queue = await world.launch(active: false)
        #expect(try await queue.change(World.id, to: german) == false)
        await world.engine.endHangs()
    }

    @Test func twoRecordingsWithTwoLanguagesRunOneAfterTheOther() async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000")
        try await pending(world)
        try await pending(world, second, date: 2_000)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: english)
        try await queue.enqueue(second, request: english)

        #expect(try await queue.change(second, to: german))
        await world.engine.becomeReady()
        try await queue.wait(for: .completed)
        try await queue.wait(for: .completed, second)
        #expect(await world.library.saves.compactMap(\.language).sorted() == ["de", "en"])
        #expect(try await world.library.transcript(for: World.id)?.language == "en")
        #expect(try await world.library.transcript(for: second)?.language == "de")
    }

    @Test func aLanguageNobodyTakesIsKeptAndNeverRun() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let first = await world.launch { $0.available = .needsSetup }
        try await first.enqueue(World.id, request: english)
        let kept = TranscriptionRequest(engine: .unassigned, language: "xx")

        #expect(try await first.change(World.id, to: kept))
        #expect(world.jobFolders.isEmpty)
        #expect(await first.jobState(for: World.id) == nil)
        let queue = await world.launch()
        await queue.resumePending()
        #expect(world.jobFolders.isEmpty)
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == kept)

        // And back to one somebody takes.
        #expect(try await queue.change(World.id, to: english))
        try await queue.wait(for: .completed)
    }

    @Test func anAudioOnlyRecordingKeepsItForLater() async throws {
        let world = try World(seconds: 10)
        try await world.add {
            $0.audioOnly = true
            $0.transcription = .failed(code: TranscriptionStatus.audioOnlyCode, message: nil)
        }
        let queue = await world.launch()
        #expect(try await queue.change(World.id, to: german))
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == german)
        #expect(await world.library.status(World.id) == .failed(code: TranscriptionStatus.audioOnlyCode, message: nil))
        #expect(world.jobFolders.isEmpty)
    }

    // MARK: Which request is the newest

    /// The hand-over read the old language before it was changed.
    @Test(arguments: [false, true]) func aHandoverNeverReplacesALaterChoice(isRunning: Bool) async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        await world.other.configure { $0.available = isRunning ? .ready : .needsSetup; $0.behaviours = [0: .hangIgnoringCancel] }
        try await queue.enqueue(World.id, request: german)
        if isRunning {
            try await eventually("the window is being heard") { await world.other.hangingCalls == 1 }
        } else {
            try await queue.wait(for: .waiting(.needsModelSetup))
        }
        #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == german)
        #expect(world.jobFolders.count == 1)
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == german)
        await world.other.endHangs()
    }

    @Test func aHandoverQueuesWhatTheRecordingAsksForNow() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        try await world.library.markTranscriptionPending(World.id, request: german)
        let queue = await world.launch()
        #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == german)
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["de"])
        // Handed over by two at once: the second comes when all is done.
        _ = try await queue.enqueuePending(World.id, request: english, origin: .person)
        #expect(world.jobFolders.isEmpty)
        #expect(await world.library.saves.count == 1)
    }

    @Test func aHandoverOfALanguageNobodyTakesStartsNothing() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let kept = TranscriptionRequest(engine: .unassigned, language: "xx")
        try await world.library.markTranscriptionPending(World.id, request: kept)
        let queue = await world.launch()
        #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == kept)
        #expect(world.jobFolders.isEmpty)
    }

    /// Chosen while the recording was being saved, and then the app ended.
    @Test(arguments: ["resumed", "handed over", "had a job"]) func anOutstandingChoiceComesBeforeTheFirstStart(way: String) async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        try await world.library.markTranscriptionPending(World.id, request: english)
        if way == "had a job" {
            let first = await world.launch { $0.available = .needsSetup }
            try await first.enqueue(World.id, request: english)
        }
        await world.outstanding.set(german)
        let queue = await world.launch()
        if way == "handed over" {
            #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == german)
        } else {
            await queue.resumePending()
        }
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["de"])
        #expect(await world.engine.offsets.isEmpty)
        #expect(await world.outstanding.taken == [german])
    }

    @Test func anOutstandingChoiceTakesTheJobThatWaits() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: english)
        await world.outstanding.set(german)
        #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == german)
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["de"])
    }

    /// Chosen during saving, then another one in Library: a hand-over must not bring the first back.
    @Test func aLaterChangeEndsAnOutstandingChoice() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: english)
        await world.outstanding.set(german)
        let french = TranscriptionRequest(engine: english.engine, language: "fr")
        #expect(try await queue.change(World.id, to: french))
        #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == french)
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == french)
    }

    /// The same for a new request, whether it makes a job, takes one over or asks again.
    @Test(arguments: ["fr", "en"]) func aNewRequestEndsAnOutstandingChoice(language: String) async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: english)
        await world.outstanding.set(german)
        let request = TranscriptionRequest(engine: english.engine, language: language)
        try await queue.enqueue(World.id, request: request)
        #expect(await world.outstanding.taken == [german])
        #expect(try await queue.enqueuePending(World.id, request: english, origin: .person) == request)
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == request)
    }

    /// What has begun goes on. The choice stays with the app, which says that it came too late.
    @Test func anOutstandingChoiceStopsNothingThatHasBegun() async throws {
        let world = try World()
        try await pending(world)
        let first = await world.launch { $0.behaviours = [1: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: english)
        try await eventually("the second window is being heard") { await world.engine.hangingCalls == 1 }
        await world.outstanding.set(german)
        let old = world.engine
        let queue = await world.launch()
        await queue.resumePending()
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.language) == ["en"])
        #expect(await world.outstanding.taken.isEmpty)
        await old.endHangs()
    }

    /// The system can take long to say whether it has a language.
    @Test func ofTwoChangesTheLaterOneStaysHoweverLongTheFirstTakes() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: TranscriptionRequest(engine: .parakeetV3))
        await world.other.configure { $0.availabilityHangs = true }
        let slow = Task { try await queue.change(World.id, to: german) }
        try await eventually("the system is asked") { await world.other.hangingCalls == 1 }
        #expect(try await queue.change(World.id, to: english))
        await world.other.endHangs()
        #expect(try await slow.value)
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == english)
        #expect(world.jobFolders.count == 1)
    }

    @Test func aChangeThatWasCalledOffWritesNothing() async throws {
        let world = try World(seconds: 10)
        try await pending(world)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: english)
        await world.other.configure { $0.availabilityHangs = true }
        let slow = Task { try await queue.change(World.id, to: german) }
        try await eventually("the system is asked") { await world.other.hangingCalls == 1 }
        slow.cancel()
        await world.other.endHangs()
        await #expect(throws: TranscriptionError.cancelled) { _ = try await slow.value }
        #expect(try await world.library.recording(World.id)?.transcriptionRequest == english)
    }
}
