import Foundation
import Testing
@testable import AVCore
@testable import AVTranscription

/// What the queue does while someone else has the gate.
@Suite(.timeLimit(.minutes(1))) struct GateWaitTests {
    private let second = RecordingID("20260101_130000")

    /// A queue whose first job waits for the gate, which "summary" holds.
    private func waiting(_ world: World) async throws -> (TranscriptionQueue, HeavyWorkGate.Lease) {
        let queue = await world.launch()
        let summary = try #require(await world.gate.tryAcquire(owner: "summary"))
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("the queue is in line") { await world.gate.waiterCount == 1 }
        try await queue.wait(for: .waiting(.deviceBusy))
        return (queue, summary)
    }

    private func noPlaceInLine(_ world: World) async throws {
        try await eventually("the place is given up") { await world.gate.waiterCount == 0 }
    }

    private func gateIsFree(_ world: World) async throws {
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(await world.gate.waiterCount == 0)
    }

    @Test func aFinishedTranscriptBehindAWaitingJobIsSaved() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        try await world.add(second) {
            $0.transcription = .pending
            $0.transcriptionRequest = World.request
        }
        try await world.add(World.id) {
            $0.transcription = .pending
            $0.transcriptionRequest = World.request
        }
        let store = JobStore(root: world.directories.transcriptionJobs)
        try store.create(JobRecord(id: UUID(), recordingID: World.id, request: World.request, sequence: 1))
        let done = JobRecord(id: UUID(), recordingID: second, request: World.request, sequence: 2)
        try store.create(done)
        try store.saveResult(Transcript(
            segments: [], language: "en", duration: 10,
            engineRun: EngineRun(
                engine: .parakeetV3, engineLabel: "parakeet-v3", model: "model", modelRevision: nil,
                requestedCompute: nil, actualCompute: nil, deviceModel: "iPhone18,2", osVersion: "26.1",
                appVersion: "0.1 (1)", completedAt: Date(timeIntervalSince1970: 0)
            )
        ), for: done.id)

        let queue = await world.launch()
        let summary = try #require(await world.gate.tryAcquire(owner: "summary"))
        await queue.resumePending()
        try await queue.wait(for: .completed, second)
        try await queue.wait(for: .waiting(.deviceBusy))
        #expect(world.log.events.isEmpty)
        #expect(await world.gate.holder == "summary")

        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        try await gateIsFree(world)
    }

    @Test func whatArrivesDuringTheWaitIsLookedAtInItsTurn() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        // This engine does not exist.
        try await world.add(second) {
            $0.transcription = .pending
            $0.transcriptionRequest = TranscriptionRequest(engine: EngineID(rawValue: "nope"))
        }
        await queue.resumePending()
        try await queue.wait(for: .waiting(.deviceBusy), second)
        #expect(await world.gate.waiterCount == 1)

        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        try await queue.waitForFailure(TranscriptionFailureCode.engineMissing, second)
        try await gateIsFree(world)
    }

    /// An engine may take its time to say whether it can run. That is no reason for the job
    /// before it to miss its turn.
    @Test func aSlowAnswerAboutALaterJobDoesNotHoldUpTheFirst() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        try await world.add(second)
        let (queue, summary) = try await waiting(world)
        try await queue.enqueue(second, request: TranscriptionRequest(engine: .appleSpeech, language: "en"))
        try await queue.wait(for: .waiting(.deviceBusy), second)
        await world.other.configure { $0.availabilityHangs = true }
        let asked = await world.engine.timesAsked
        await queue.resumePending()
        try await eventually("another round") { await world.engine.timesAsked > asked }

        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        try await eventually("the turn of the second") { await world.other.hangingCalls == 1 }
        await world.other.endHangs()
        try await queue.wait(for: .completed, second)
        try await gateIsFree(world)
        #expect(world.log.count("prepare") == 2 && world.log.count("unload") == 2)
    }

    /// The turn comes while the engine is still being asked, and then nobody wants it.
    @Test(arguments: [true, false], [true, false])
    func aTurnThatNobodyUsesIsGivenBackAtOnce(cancelled: Bool, granted: Bool) async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        await world.engine.configure { $0.availabilityHangs = true }
        await queue.resumePending()
        try await eventually("the engine is asked") { await world.engine.hangingCalls == 1 }
        if granted {
            await world.gate.release(summary)
            try await eventually("the queue has its turn") { await !queue.isInLine }
            #expect(await world.gate.holder == "transcription")
        }
        if cancelled { await queue.cancel(World.id) } else { await queue.setAppActive(false) }
        try await noPlaceInLine(world)
        try await eventually("the gate is not held") { await world.gate.holder == (granted ? nil : "summary") }
        #expect(await world.engine.hangingCalls == 1)

        if !granted { await world.gate.release(summary) }
        await world.engine.endHangs()
        if cancelled { try await queue.enqueue(World.id, request: World.request) } else { await queue.setAppActive(true) }
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare") == 1 && world.log.count("unload") <= 1)
        try await gateIsFree(world)
        #expect(world.log.count("unload") == 1)
    }

    @Test func cancellingTheWaitingJobGivesUpThePlace() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        try await world.add(second)
        let (queue, summary) = try await waiting(world)
        await queue.cancel(World.id)
        guard case .failed(TranscriptionFailureCode.cancelled, _)? = await queue.jobState(for: World.id) else {
            Issue.record("not cancelled at once")
            return
        }
        try await noPlaceInLine(world)

        try await queue.enqueue(second, request: World.request)
        await world.gate.release(summary)
        try await queue.wait(for: .completed, second)
        #expect(world.log.count("prepare") == 1)
        try await gateIsFree(world)
    }

    @Test func aDeletedRecordingGivesUpThePlace() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        await world.library.remove(World.id)
        await queue.dropJobIfDeleted(World.id)
        try await noPlaceInLine(world)
        await world.gate.release(summary)
        try await gateIsFree(world)
        #expect(world.log.events.isEmpty)
    }

    @Test func aJobThatNeedsSetupNowGivesUpThePlace() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        await world.engine.configure { $0.available = .needsSetup }
        await queue.resumePending()
        try await queue.wait(for: .waiting(.needsModelSetup))
        try await noPlaceInLine(world)
        await world.gate.release(summary)
        await world.engine.becomeReady()
        try await queue.wait(for: .completed)
        try await gateIsFree(world)
    }

    @Test func aReplacedJobKeepsThePlaceAndRunsAsAsked() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        try await queue.enqueue(World.id, request: TranscriptionRequest(engine: .appleSpeech, language: "en"))
        try await queue.wait(for: .waiting(.deviceBusy))
        #expect(await world.gate.waiterCount == 1)
        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare parakeet") == 0 && world.log.count("prepare apple") == 1)
        try await gateIsFree(world)
    }

    @Test func leavingTheAppGivesUpThePlaceAndReturningAsksAgain() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        await queue.setAppActive(false)
        #expect(await queue.jobState(for: World.id) == .waiting(.appNotActive))
        try await noPlaceInLine(world)

        await queue.setAppActive(true)
        try await eventually("the queue is in line again") { await world.gate.waiterCount == 1 }
        try await queue.wait(for: .waiting(.deviceBusy))
        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare") == 1)
        try await gateIsFree(world)
    }

    @Test func twoWaitingJobsRunInOrderWithOneLoad() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        try await world.add(second)
        let (queue, summary) = try await waiting(world)
        try await queue.enqueue(second, request: World.request)
        try await queue.wait(for: .waiting(.deviceBusy), second)
        #expect(await world.gate.waiterCount == 1)

        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        try await queue.wait(for: .completed, second)
        try await gateIsFree(world)
        #expect(world.log.count("prepare") == 1 && world.log.count("unload") == 1)
        #expect(await world.library.saves.count == 2)
        #expect(world.log.events.allSatisfy { $0.hasSuffix("gate:transcription") })
    }

    /// The gate is handed over while the place is being given up, one way or the
    /// other round. Either way it comes back.
    @Test(arguments: [true, false]) func aGrantThatCrossesTheGivingUpIsNotLost(releaseFirst: Bool) async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        for _ in 0..<50 {
            let summary = try #require(await world.gate.tryAcquire(owner: "summary"))
            try await queue.enqueue(World.id, request: World.request)
            try await eventually("the queue is in line") { await world.gate.waiterCount == 1 }
            let gate = world.gate
            if releaseFirst {
                async let released: Void = gate.release(summary)
                await queue.cancel(World.id)
                await released
            } else {
                async let cancelled: Void = queue.cancel(World.id)
                await gate.release(summary)
                await cancelled
            }
            try await gateIsFree(world)
        }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        try await gateIsFree(world)
    }

    /// The late end of the first place must not take the second one with it.
    @Test func aSecondPlaceInLineOutlivesTheFirst() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let (queue, summary) = try await waiting(world)
        for _ in 0..<20 {
            await queue.setAppActive(false)
            await queue.setAppActive(true)
        }
        try await eventually("one place in line") { await world.gate.waiterCount == 1 }
        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        try await gateIsFree(world)
    }

    @Test func waitingForTheGateDoesNotKeepTheQueueAlive() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        var strong: TranscriptionQueue? = try await waiting(world).0
        weak let queue = strong
        #expect(queue != nil)
        strong = nil
        try await noPlaceInLine(world)
        #expect(queue == nil)
    }
}
