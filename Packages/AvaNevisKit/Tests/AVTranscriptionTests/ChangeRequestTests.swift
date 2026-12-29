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
        await queue.setAppActive(true)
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
}
