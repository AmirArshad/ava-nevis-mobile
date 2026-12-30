import Foundation
import Testing
@testable import AVCore
@testable import AVTranscription

/// What is done while someone else has the gate.
@Suite(.timeLimit(.minutes(1))) struct GateWaitTests {
    private let second = RecordingID("20260101_130000")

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
}
