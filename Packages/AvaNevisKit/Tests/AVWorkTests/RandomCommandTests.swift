import AVCore
import Foundation
import Testing
@testable import AVWork

/// Any commands in any order, with interruptions, calls that hang and a full disk: never two
/// models, nothing twice, nothing lost, and an end once the interruptions stop.
@Suite(.timeLimit(.minutes(2))) struct RandomCommandTests {
    struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Jobs that were asked for, and those that a person ended.
    private actor Notes {
        var asked: Set<WorkJobID> = [], cancelled: Set<WorkJobID> = [], failed: Set<WorkJobID> = []
        var deleted: Set<RecordingID> = []
        func ask(_ id: WorkJobID) { asked.insert(id) }
        func cancel(_ id: WorkJobID) { cancelled.insert(id) }
        func fail(_ id: WorkJobID) { failed.insert(id) }
        func delete(_ id: RecordingID) { deleted.insert(id) }
    }

    private static let recordings = (0..<4).map { RecordingID("r\($0)") }

    private func command(_ launch: Launch, _ notes: Notes, _ dice: inout Dice) async {
        let world = launch.world, queue = launch.queue
        let recording = Self.recordings.randomElement(using: &dice)!
        let job = await queue.snapshot().jobs.randomElement(using: &dice)?.id
        let isOn = Bool.random(using: &dice)
        switch Int.random(in: 0..<100, using: &dice) {
        case ..<14:
            // The real one refuses what is deleted.
            if world.state.recordings.contains(recording) { await launch.transcribe(recording) }
        case ..<30:
            guard world.state.recordings.contains(recording) else { return }
            let id = await queue.add(isOn ? .summary : .speakers, for: recording, WorkRequest(), origin: .person)
            await notes.ask(id)
        case ..<38: if let job { try? await queue.doNext(job) }
        case ..<43: if let job { try? await queue.pause(job) }
        case ..<50: if let job { try? await queue.resume(job) }
        case ..<53:
            if let job {
                if (try? await queue.cancel(job)) != nil { await notes.cancel(job) }
            }
        case ..<57: if let job { try? await queue.retry(job) }
        case ..<63: await queue.setRecording(isOn)
        case ..<70: await queue.setAppActive(isOn)
        case ..<74:
            world.isHot = isOn
            world.clock.pass()
            world.rest.pass()
        case ..<78: await queue.memoryWarning()
        case ..<82: await queue.setLowPower(isOn)
        case ..<83:
            await launch.transcription.set { $0.isUnprepared = true }
            await queue.readinessChanged(.transcription)
        case ..<86: await launch.performers.randomElement(using: &dice)!.become(isOn ? .ready : .missing(nil))
        case ..<89:
            let performer = launch.performers.randomElement(using: &dice)!
            if isOn { await performer.set { $0.hangs = true } } else { await performer.endHang() }
        case ..<90: world.isFull = isOn
        case ..<91: await queue.transcriptionsCanBeRead(isOn)
        case ..<92:
            await notes.delete(recording)
            world.change { $0.recordings.remove(recording) }
            await queue.recordingWasDeleted(recording)
        default: for _ in 0..<Int.random(in: 1...40, using: &dice) { await Task.yield() }
        }
    }

    /// The interruptions stop, and the person goes on with what they paused.
    private func settle(_ launch: Launch) async throws {
        let world = launch.world
        (world.isFull, world.isHot) = (false, false)
        for performer in launch.performers {
            await performer.endHang()
            await performer.become(.ready)
        }
        await launch.queue.setRecording(false)
        await launch.queue.transcriptionsCanBeRead(true)
        await launch.queue.setAppActive(true)
        for job in await launch.queue.snapshot().jobs { try? await launch.queue.resume(job.id) }
        let state = world.state
        for (id, job) in state.transcriptions where state.saved.contains(where: { $0.job == id }) {
            await launch.transcription.finishSaved(SavedTranscription(id: id, recordingID: job.recording, sequence: job.sequence))
        }
        try await launch.isDone()
    }

    private func expectNothingTwice(_ world: Installation, _ comment: Comment) {
        let state = world.state
        #expect(world.meter.highest <= 1, comment)
        #expect(Set(state.saved).count == state.saved.count, comment)
        #expect(state.transcriptions.isEmpty, comment)
    }

    /// A few side by side: hundreds at once would only show how busy the Mac is.
    @Test(arguments: UInt64(0)..<8) func itAlwaysEnds(_ lane: UInt64) async throws {
        for number in UInt64(0)..<6 { try await itEnds(lane * 1_000 + number) }
    }

    private func itEnds(_ seed: UInt64) async throws {
        let world = try Installation(), notes = Notes()
        world.change { $0.recordings = Set(Self.recordings) }
        world.recordKills()
        let launch = await Launch(world, wantsSpeakers: true)
        let endings = await launch.queue.endings()
        let listening = Task { for await ending in endings { if case .failed = ending.result { await notes.fail(ending.job.id) } } }
        await withTaskGroup(of: Void.self) { group in
            for person in UInt64(0)..<2 {
                group.addTask {
                    var dice = Dice(state: seed &* 1_000_003 &+ person)
                    for _ in 0..<60 { await command(launch, notes, &dice) }
                }
            }
        }
        try await settle(launch)
        expectNothingTwice(world, "seed \(seed)")

        // Every job that was asked for is done, or there is a reason that somebody saw.
        let state = world.state, rows = await launch.queue.snapshot().jobs
        // One that could not be written is only a row.
        #expect(Set(world.files.keys).isSubset(of: rows.map { "\($0.id.rawValue.uuidString).json" }), "seed \(seed)")
        if await notes.deleted.isEmpty {
            for id in await notes.asked.subtracting(notes.cancelled) where !state.saved.contains(where: { $0.job == id }) {
                try await eventually("seed \(seed): \(id) was not lost") { await notes.failed.contains(id) }
            }
        }
        listening.cancel()

        // And a few of the moments at which the app could have ended.
        var dice = Dice(state: seed)
        for kill in world.recordedKills.shuffled(using: &dice).prefix(4) {
            let after = try Installation(kill.state, files: kill.files)
            let next = await Launch(after, wantsSpeakers: true)
            try await settle(next)
            expectNothingTwice(after, "after a kill, seed \(seed)")
            for (id, job) in kill.state.transcriptions where kill.state.recordings.contains(job.recording) {
                let results = after.state.saved.filter { $0.job == id }
                #expect(results.count == 1, "after a kill, seed \(seed)")
            }
        }
    }
}
