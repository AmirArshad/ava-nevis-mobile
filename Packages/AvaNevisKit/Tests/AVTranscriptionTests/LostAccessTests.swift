import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// Saved jobs can no longer be read while a job is on its way to a model, or runs.
@Suite struct LostAccessTests {
    private static let other = RecordingID("20260101_130000")
    private static let otherRequest = TranscriptionRequest(engine: .appleSpeech, language: "en")

    /// The saved work of the second recording is refused, and a question about it finds that out.
    private func loseAccess(_ queue: TranscriptionQueue, _ world: World) async {
        do {
            try setReadable(false, in: world)
            await #expect(throws: TranscriptionError.self) {
                try await queue.change(Self.other, to: TranscriptionRequest(engine: .appleSpeech, language: "de"))
            }
            #expect(await queue.hasNoAccess)
        } catch { Issue.record(error) }
    }

    private func setReadable(_ readable: Bool, in world: World) throws {
        let folder = try #require(world.jobFolders.first {
            (try? Data(contentsOf: $0.appendingPathComponent("job.json")))
                .flatMap { try? JSONDecoder().decode(JobRecord.self, from: $0) }?.recordingID == Self.other
                || !FileManager.default.isReadableFile(atPath: $0.path)
        })
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o755 : 0], ofItemAtPath: folder.path)
    }

    private func reopen(_ queue: TranscriptionQueue, _ world: World) async throws {
        try setReadable(true, in: world)
        await world.desk.setAppActive(false)
        await world.desk.setAppActive(true)
        for id in [World.id, Self.other] { try await queue.wait(for: .completed, id) }
        #expect(await world.library.saves.count == 2)
        #expect(world.jobFolders.isEmpty)
    }

    enum Moment: CaseIterable { case availability, identity, loadKey, sound }

    @Test(arguments: Moment.allCases) func noModelIsCalledAfterIt(_ moment: Moment) async throws {
        let world = try World()
        try await world.add()
        try await world.add(Self.other)
        let lost = OnceBox(), done = DispatchSemaphore(value: 0)
        if moment == .sound {
            world.decoder.whileReading = {
                guard let work = lost.take() else { return }
                Task { await work(); done.signal() }
                done.wait()
            }
        }
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(Self.other, request: Self.otherRequest)
        lost.set { await loseAccess(queue, world) }
        let lose: @Sendable () async -> Void = { if let work = lost.take() { await work() } }
        await world.engine.configure {
            switch moment {
            case .availability: $0.availabilityHangs = true
            case .identity: $0.beforeIdentity = lose
            case .loadKey: $0.beforeLoadKey = lose
            case .sound: break
            }
        }
        await world.desk.setAppActive(true)
        if moment == .availability {
            let engine = world.engine
            try await eventually("it is asked") { await engine.hangingCalls == 1 }
            await lose()
            await engine.endHangs()
        }
        try await eventually("access is lost") { await queue.hasNoAccess }
        try await eventually("the queue is at rest") { await world.desk.isAtRest }
        #expect(await world.gate.holder == nil)
        #expect(world.log.count("window") == 0)
        // To read the sound, the model has to be there already, and it goes again.
        #expect(world.log.count("prepare") == (moment == .sound ? 1 : 0))
        #expect(world.log.count("unload") == (moment == .sound ? 1 : 0))
        try await queue.wait(for: .waiting(.deviceBusy))
        try await reopen(queue, world)
    }

    /// The window that runs is finished and kept. The next one waits, also when the app then
    /// leaves the screen, where a model otherwise stays for a moment.
    @Test(arguments: [false, true]) func aRunningJobStopsAtTheEndOfItsWindow(leaves: Bool) async throws {
        let world = try World()
        try await world.add()
        try await world.add(Self.other)
        let queue = await world.launch()
        await world.engine.configure {
            $0.beforeWindow = {
                guard $0 == 0 else { return }
                await loseAccess(queue, world)
                if leaves { await world.desk.setAppActive(false) }
            }
        }
        // Both are there before the first one starts.
        await world.desk.setAppActive(false)
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(Self.other, request: Self.otherRequest)
        await world.desk.setAppActive(true)
        try await eventually("access is lost") { await queue.hasNoAccess }
        try await eventually("the queue is at rest") { await world.desk.isAtRest }
        #expect(await world.gate.holder == nil)
        #expect(world.log.events.map { String($0.prefix(6)) } == ["prepar", "window", "unload"])
        #expect(world.windowFiles == 1)

        try await reopen(queue, world)
        #expect(await world.engine.offsets.count == 3)
    }

    /// A window that failed is not tried again without access, and that is no failure of the job.
    @Test func aFailedWindowIsNotTriedAgain() async throws {
        let world = try World()
        try await world.add()
        try await world.add(Self.other)
        let queue = await world.launch(active: false) { $0.behaviours = [0: .fail] }
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await loseAccess(queue, world) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(Self.other, request: Self.otherRequest)
        await world.desk.setAppActive(true)
        try await eventually("access is lost") { await queue.hasNoAccess }
        try await eventually("the queue is at rest") { await world.desk.isAtRest }
        #expect(world.log.count("window") == 1)
        try await queue.wait(for: .waiting(.deviceBusy))
        try await reopen(queue, world)
    }

    /// The model that a pause kept for a moment goes at once.
    @Test func aKeptModelGoes() async throws {
        let world = try World()
        try await world.add()
        try await world.add(Self.other)
        let queue = await world.launch(active: false)
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await world.desk.setAppActive(false) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(Self.other, request: Self.otherRequest)
        await world.desk.setAppActive(true)
        try await eventually("it paused") { await queue.jobState(for: World.id) == .waiting(.appNotActive) && world.windowFiles == 1 }
        try await eventually("the queue is at rest") { await world.desk.isAtRest }
        #expect(world.log.count("unload") == 0)
        await loseAccess(queue, world)
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(world.log.count("unload") == 1)
        try await reopen(queue, world)
    }
}
