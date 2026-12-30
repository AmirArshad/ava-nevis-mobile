import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// The app moves a recording to Recently Deleted first and then calls `cancel`. To the
/// queue it is a recording that the library no longer lists.
@Suite(.timeLimit(.minutes(1))) struct DeletedRecordingTests {
    private static let pending: @Sendable (inout Recording) -> Void = {
        $0.transcription = .pending
        $0.transcriptionRequest = World.request
    }

    /// Everything the queue reports from now on.
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [TranscriptionJobState] = []
        private var task: Task<Void, Never>?

        init(_ queue: TranscriptionQueue) async {
            let updates = await queue.jobUpdates()
            task = Task { for await update in updates { self.lock.withLock { self.states.append(update.state) } } }
        }

        deinit { task?.cancel() }

        var hasFailure: Bool {
            lock.withLock { states.contains { if case .failed = $0 { true } else { false } } }
        }
    }

    private func expectNoTrace(_ world: World, _ queue: TranscriptionQueue, _ reports: Reports) async throws {
        try await eventually("the queue lets go") { await queue.jobState(for: World.id) == nil && world.jobFolders.isEmpty }
        try await eventually("the device is free") { await world.gate.holder == nil }
        #expect(!reports.hasFailure)
        #expect(await queue.jobState(for: World.id) == nil)
        #expect(await world.library.saves.isEmpty)
        // Not in this launch and not in the next one.
        await queue.resumePending()
        #expect(world.jobFolders.isEmpty)
        let next = await world.launch()
        await next.resumePending()
        #expect(await next.jobState(for: World.id) == nil)
        #expect(await world.engine.offsets.isEmpty)
        #expect(world.jobFolders.isEmpty)
    }

    @Test(arguments: [true, false]) func aDeletedRecordingLeavesTheQueueWithoutAFailure(running: Bool) async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch(active: running) { $0.behaviours = [1: .hang] }
        try await queue.enqueue(World.id, request: World.request)
        let engine = world.engine
        if running { try await eventually("the second window runs") { await engine.offsets.count == 2 } }
        let reports = await Reports(queue)
        await world.library.remove(World.id)
        await queue.cancel(World.id)
        try await expectNoTrace(world, queue, reports)
    }

    /// The app ended between the two calls, or the job came to an end by itself.
    @Test(arguments: ["the engine fails", "the audio ends", "the save"]) func alsoWithoutACancel(_ end: String) async throws {
        let world = try World()
        try await world.add()
        let library = world.library
        if end == "the save" { await library.setSaveBehaviour(.deletedBeforeSaving) }
        let queue = await world.launch(active: false) { engine in
            engine.failsAlways = end == "the engine fails"
            if end != "the save" { engine.beforeWindow = { _ in await library.remove(World.id) } }
        }
        try await queue.enqueue(World.id, request: World.request)
        let reports = await Reports(queue)
        await world.desk.setAppActive(true)
        try await expectNoTrace(world, queue, reports)
    }

    @Test func resumingDropsAWaitingJobOfADeletedRecording() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: World.request)
        let reports = await Reports(queue)
        await world.library.remove(World.id)
        await queue.resumePending()
        try await expectNoTrace(world, queue, reports)
    }

    /// A cancellation that the library could not take is not told to it after a restore.
    @Test func anUntoldFailureGoesWithTheRecording() async throws {
        let world = try World()
        try await world.add(World.id, Self.pending)
        let queue = await world.launch(active: false)
        await queue.resumePending()
        await world.library.setRefusesFailures(true)
        await queue.cancel(World.id)
        #expect(world.jobFolders.count == 1)
        await world.library.setRefusesFailures(false)
        await world.library.remove(World.id)
        await queue.cancel(World.id)
        #expect(world.jobFolders.isEmpty)
        #expect(await queue.jobState(for: World.id) == nil)
    }

    @Test(arguments: [true, false]) func aRestoredRecordingIsQueuedAgain(relaunch: Bool) async throws {
        let world = try World()
        try await world.add()
        var queue = await world.launch { $0.behaviours = [1: .hang] }
        try await queue.enqueue(World.id, request: World.request)
        let engine = world.engine
        try await eventually("the second window runs") { await engine.offsets.count == 2 }
        let recording = try #require(await world.library.recording(World.id))
        #expect(recording.transcription == .pending)
        await world.library.remove(World.id)
        await queue.cancel(World.id)
        if relaunch { queue = await world.launch() }

        // The restore brings the row back as it was.
        try await world.library.add(recording)
        await queue.resumePending()
        try await queue.wait(for: .completed)
        #expect(try await world.library.transcript(for: World.id)?.wordTexts == world.words.map(\.text))
        #expect(world.jobFolders.isEmpty)
    }
}
