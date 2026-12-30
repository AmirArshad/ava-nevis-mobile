import AVCore
import AVLibrary
import Foundation
import Testing
@testable import AVTranscription

/// A transcript with hand-made things is replaced only with an answer for it as it is.
@Suite(.timeLimit(.minutes(1))) struct ReplacementTests {
    private static let handwork = TranscriptHandwork(speakerNames: ["Sara"], textEdited: false, stamp: "one")
    private static let changed = TranscriptHandwork(speakerNames: ["Sara", "Robin"], textEdited: false, stamp: "two")

    private static func answered(_ stamp: String = "one", _ choice: ReplacedTranscriptChoice = .keepAlongside) -> TranscriptionRequest {
        var request = World.request
        request.replacement = ReplacementAnswer(choice: choice, stamp: stamp)
        return request
    }

    private func world(seconds: Double = 80, _ handwork: TranscriptHandwork? = handwork) async throws -> World {
        let world = try World(seconds: seconds)
        try await world.add { $0.transcription = .completed }
        await world.library.setHandwork(handwork)
        return world
    }

    private func expectNotConfirmed(_ world: World, _ queue: TranscriptionQueue) async throws {
        try await queue.waitForFailure(TranscriptionFailureCode.replacementNotConfirmed)
        guard case .failed(TranscriptionFailureCode.replacementNotConfirmed, _?)? = await world.library.status(World.id) else {
            Issue.record("the library was not told")
            return
        }
        #expect(await world.library.saves.isEmpty)
        #expect(await world.library.handwork[World.id] != nil)
        #expect(world.jobFolders.isEmpty)
        // Nor at the next launch.
        let next = await world.launch()
        await next.resumePending()
        #expect(await next.jobState(for: World.id) == nil)
        #expect(await world.engine.offsets.isEmpty)
    }

    // MARK: Asking

    @Test(arguments: [nil, "old"]) func withoutTheRightAnswerNothingIsQueued(stamp: String?) async throws {
        let world = try await world()
        let queue = await world.launch()
        let request = stamp.map { Self.answered($0) } ?? World.request
        await #expect(throws: TranscriptionError.replacementNeedsAnswer(Self.handwork)) { try await queue.enqueue(World.id, request: request) }
        #expect(world.jobFolders.isEmpty && world.log.events.isEmpty)
        #expect(await queue.jobState(for: World.id) == nil)
        #expect(await world.library.status(World.id) == .completed)
        #expect(await world.library.records[World.id]?.transcriptionRequest == nil)
    }

    @Test func aLibraryThatCannotSayIsNoPermission() async throws {
        let world = try await world(nil)
        await world.library.setHandworkIsUnreadable(true)
        let queue = await world.launch()
        await #expect(throws: TranscriptionError.self) { try await queue.enqueue(World.id, request: Self.answered()) }
        #expect(world.jobFolders.isEmpty)
        #expect(await world.library.status(World.id) == .completed)
    }

    @Test(arguments: [ReplacedTranscriptChoice.keepAlongside, .replace]) func theAnswerGoesToTheLibrary(_ choice: ReplacedTranscriptChoice) async throws {
        let world = try await world()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: Self.answered("one", choice))
        try await queue.wait(for: .completed)
        #expect(await world.library.answers == [ReplacementAnswer(choice: choice, stamp: "one")])
    }

    /// Nothing hand-made: nobody is asked and nothing is different.
    @Test func withoutHandMadeThingsNothingIsAsked() async throws {
        let world = try await world(TranscriptHandwork(speakerNames: [], textEdited: false, stamp: "one"))
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.library.answers == [nil])
    }

    // MARK: Another answer

    @Test func anotherAnswerKeepsWhatIsDone() async throws {
        let world = try await world()
        let first = await world.launch { $0.behaviours = [2: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: Self.answered("one", .replace))
        let engine = world.engine
        try await eventually("two windows are done") { await engine.offsets.count == 3 }
        let folder = world.jobFolders
        await world.library.setHandwork(Self.changed)
        await #expect(throws: TranscriptionError.replacementNeedsAnswer(Self.changed)) {
            try await first.enqueue(World.id, request: Self.answered("one", .replace))
        }
        try await first.enqueue(World.id, request: Self.answered("two"))
        #expect(world.jobFolders == folder && world.windowFiles == 2)
        #expect(try JobStore(root: world.directories.transcriptionJobs).loadAll().map(\.request) == [Self.answered("two")])
        #expect(await world.library.records[World.id]?.transcriptionRequest == Self.answered("two"))

        // The running call goes on with the new answer.
        await engine.endHangs()
        try await first.wait(for: .completed)
        #expect(await engine.offsets.count == 3)
        #expect(await world.library.answers == [ReplacementAnswer(choice: .keepAlongside, stamp: "two")])
    }

    @Test func anotherAnswerThatCannotBeStoredChangesNothing() async throws {
        let world = try await world()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: Self.answered("one"))
        await world.library.setRefusesPending(true)
        await #expect(throws: TranscriptionError.self) { try await queue.enqueue(World.id, request: Self.answered("one", .replace)) }
        #expect(try JobStore(root: world.directories.transcriptionJobs).loadAll().map(\.request) == [Self.answered("one")])
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.library.answers.map(\.?.choice) == [.keepAlongside])
    }

    /// The app ended between the job file and the library.
    @Test func theLibraryHearsOfAnAnswerAtTheNextLaunch() async throws {
        let world = try await world()
        let first = await world.launch(active: false)
        try await first.enqueue(World.id, request: Self.answered("one", .replace))
        let store = JobStore(root: world.directories.transcriptionJobs)
        var record = try #require(try store.loadAll().first)
        record.request = Self.answered("one", .keepAlongside)
        try store.save(record)
        let second = await world.launch(active: false)
        await second.resumePending()
        #expect(await world.library.records[World.id]?.transcriptionRequest == record.request)
    }

    // MARK: Names that change on the way

    @Test func namesThatChangeWhileAJobRuns() async throws {
        let world = try await world()
        let library = world.library
        let queue = await world.launch { $0.beforeWindow = { if $0 == 2 { await library.setHandwork(Self.changed) } } }
        try await queue.enqueue(World.id, request: Self.answered())
        try await expectNotConfirmed(world, queue)
        guard case .failed(_, let message?)? = await library.status(World.id) else { return }
        #expect(message.contains("changed after you answered"))
    }

    @Test func namesThatChangeWhileAJobWaits() async throws {
        let world = try await world()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: Self.answered())
        await world.library.setHandwork(Self.changed)
        await world.desk.setAppActive(true)
        try await queue.waitForFailure(TranscriptionFailureCode.replacementNotConfirmed)
        #expect(world.log.events.isEmpty)
        try await expectNotConfirmed(world, queue)
    }

    /// The first names, given while the first job without an answer runs.
    @Test func firstNamesWhileAJobRuns() async throws {
        let world = try await world(nil)
        let library = world.library
        let queue = await world.launch { $0.beforeWindow = { if $0 == 1 { await library.setHandwork(Self.handwork) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await expectNotConfirmed(world, queue)
    }

    @Test func aTranscriptThatCannotBeReadIsNotReplaced() async throws {
        let world = try await world()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: Self.answered())
        await world.library.setHandworkIsUnreadable(true)
        await world.desk.setAppActive(true)
        try await queue.waitForFailure(TranscriptionFailureCode.saveFailed)
        #expect(world.log.events.isEmpty)
        #expect(await world.library.saves.isEmpty)
    }

    // MARK: Relaunch

    /// Also when no model is set up and nothing could run: it does not wait for ever.
    @Test(arguments: [nil, "old"], [true, false]) func aPendingRecordingWithoutAnAnswerIsEnded(stamp: String?, ready: Bool) async throws {
        let world = try await world()
        let request = stamp.map { Self.answered($0) } ?? World.request
        try await world.library.markTranscriptionPending(World.id, request: request)
        let queue = await world.launch(active: ready) { $0.available = ready ? .ready : .needsSetup }
        await queue.resumePending()
        #expect(world.log.events.isEmpty)
        try await expectNotConfirmed(world, queue)
    }

    @Test func aPendingRecordingWithTheAnswerGoesOn() async throws {
        let world = try await world()
        try await world.library.markTranscriptionPending(World.id, request: Self.answered())
        let queue = await world.launch()
        await queue.resumePending()
        try await queue.wait(for: .completed)
        #expect(await world.library.answers.map(\.?.choice) == [.keepAlongside])
    }

    /// `job.json` of the version before this one, byte for byte in its shape.
    @Test(arguments: [true, false]) func anOldJobFile(handMade: Bool) async throws {
        let world = try await world(handMade ? Self.handwork : nil)
        let id = UUID()
        let folder = world.directories.transcriptionJobs.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            {"id":"\(id.uuidString)","recordingID":"\(World.id)","request":{"engine":"\(EngineID.parakeetV3.rawValue)","language":"en"},"sequence":4,"starts":1,"startedAtWindow":0}
            """.utf8).write(to: folder.appendingPathComponent("job.json"))
        let queue = await world.launch()
        await queue.resumePending()
        if handMade {
            try await expectNotConfirmed(world, queue)
        } else {
            try await queue.wait(for: .completed)
            #expect(await world.library.saves.count == 1)
        }
    }

    // MARK: Around the save

    @Test(arguments: [false, true]) func aCrashAtTheSaveKeepsTheOldOneOnce(alreadySaved: Bool) async throws {
        let world = try await world(nil)
        try await world.library.saveTranscript(Transcript(segments: [], language: nil, duration: 1, engineRun: EngineRun(
            engine: .appleSpeech, engineLabel: "Old", model: "old", deviceModel: "", osVersion: "", appVersion: "", completedAt: .distantPast
        )), for: World.id)
        await world.library.setHandwork(Self.handwork)
        await world.library.setSaveBehaviour(alreadySaved ? .hangAfterSaving : .hangBeforeSaving)
        let first = await world.launch()
        try await first.enqueue(World.id, request: Self.answered())
        try await eventually("the save") { await world.library.saveCalls == 2 }
        await world.library.setSaveBehaviour(.normal)
        // Named again before the queue looks: that is the new transcript, and its job is done.
        if alreadySaved { await world.library.setHandwork(Self.changed) }
        let second = await world.launch { $0.available = .needsSetup }
        await second.resumePending()
        try await second.wait(for: .completed)
        #expect(await world.library.saves.count == 2)
        #expect(await world.library.kept.map(\.engineRun.engineLabel) == ["Old"])
        #expect(world.jobFolders.isEmpty)
    }

    // MARK: With the real library

    /// The stamp, the answer and the engine run all go through `meetings.json` here.
    @Test func theRealLibraryKeepsOneVersion() async throws {
        let world = try World(seconds: 10)
        let directories = world.directories
        try FileManager.default.createDirectory(at: directories.captures, withIntermediateDirectories: true)
        let audio = directories.captures.appendingPathComponent("final.opus")
        try Data("audio".utf8).write(to: audio)
        func library() -> FileRecordingLibrary { FileRecordingLibrary(directories: directories) }
        let id = try await library().commit(FinishedCapture(
            sessionID: CaptureSessionID(rawValue: "s"), audioFile: audio, startedAt: Date(timeIntervalSince1970: 1_000), duration: 10,
            audioOnly: false, endReason: .stopped, gaps: [], markers: [], input: nil, transcription: World.request
        ))
        let old = EngineRun(
            engine: .appleSpeech, engineLabel: "Apple Speech", model: "en", deviceModel: "iPhone18,2", osVersion: "26.1",
            appVersion: "0.1", completedAt: Date(timeIntervalSince1970: 2_000)
        )
        try await library().saveTranscript(Transcript(
            segments: [TranscriptSegment(start: 0, end: 1, text: "Old.", speaker: "Speaker 1")], language: "en", duration: 10, engineRun: old
        ), for: id)
        // The user names the speaker.
        let list = directories.recordings.appendingPathComponent("meetings.json")
        var rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: list)) as? [[String: Any]])
        rows[0]["ai"] = ["diarization": ["speakerNames": ["Speaker 1": "Sara"]]]
        try JSONSerialization.data(withJSONObject: rows).write(to: list)

        var desks: [Desk] = []
        func queue(active: Bool) async -> TranscriptionQueue {
            let gate = HeavyWorkGate()
            let engine = ScriptedEngine(words: world.words, gate: gate)
            let queue = TranscriptionQueue(
                library: library(), decoder: world.decoder, gate: gate, directories: directories, environment: World.environment,
                registrations: [.init(id: .parakeetV3) { engine }]
            )
            desks.append(await Desk.started(gate, queue, isActive: active))
            return queue
        }
        let first = await queue(active: false)
        guard case .replacementNeedsAnswer(let handwork)? = await #expect(throws: TranscriptionError.self, performing: {
            try await first.enqueue(id, request: World.request)
        }) else { return }
        #expect(handwork.speakerNames == ["Sara"])
        var request = World.request
        request.replacement = ReplacementAnswer(choice: .keepAlongside, stamp: handwork.stamp)
        try await first.enqueue(id, request: request)
        // The job file is lost, so the answer comes back from the library.
        try FileManager.default.removeItem(at: directories.transcriptionJobs)
        let second = await queue(active: true)
        await second.resumePending()
        try await second.wait(for: .completed, id)
        let versions = try await library().transcriptVersions(for: id)
        #expect(versions.map(\.speakerNames) == [["Sara"]] && versions.map(\.engineRun) == [old])

        // The app ended after the save: the job and its result are still there.
        let saved = try #require(await library().transcript(for: id))
        let store = JobStore(root: directories.transcriptionJobs)
        let record = JobRecord(id: UUID(), recordingID: id, request: request, sequence: 9)
        try store.create(record)
        try store.saveResult(saved, for: record.id)
        let third = await queue(active: true)
        await third.resumePending()
        try await third.wait(for: .completed, id)
        #expect(try await library().transcriptVersions(for: id) == versions)
        #expect(try store.loadAll().isEmpty)
    }
}
