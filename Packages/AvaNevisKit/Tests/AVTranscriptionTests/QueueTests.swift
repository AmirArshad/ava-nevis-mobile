import AVCore
import Foundation
import Testing
@testable import AVTranscription

@Suite(.timeLimit(.minutes(1))) struct QueueTests {
    // MARK: Happy path

    @Test func severalWindowsBecomeOneTranscript() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        let updates = await queue.jobUpdates()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)

        let transcript = try #require(try await world.library.transcript(for: World.id))
        // Every word once and in order, also around both cuts.
        #expect(transcript.wordTexts == world.words.map(\.text))
        let timed = transcript.segments.flatMap { $0.words ?? [] }
        for (heard, spoken) in zip(timed, world.words) {
            #expect(abs(heard.start - spoken.start) < 1e-6 && abs(heard.end - spoken.end) < 1e-6)
        }
        #expect(transcript.duration == 80)
        #expect(await world.engine.offsets.count == 3)
        #expect(await world.library.status(World.id) == .completed)
        #expect(world.jobFolders.isEmpty)

        var states: [TranscriptionJobState] = []
        for await update in updates {
            states.append(update.state)
            if update.state == .completed { break }
        }
        #expect(states.first == .waiting(.queued))
        #expect(states[1] == .preparing)
        let fractions = states.compactMap { if case .running(let fraction) = $0 { fraction } else { nil } }
        #expect(fractions.first == 0 && fractions.last == 1 && fractions == fractions.sorted() && fractions.count == 4)
    }

    @Test func aWordAcrossTheCutIsKeptWhole() async throws {
        // No silence at all, and long words back to back.
        let words = (0..<60).map { SpokenWord(start: Double($0) * 0.9, end: Double($0) * 0.9 + 0.88, text: "x\($0)") }
        let world = try World(seconds: 55, silences: [], words: words)
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        let timed = try #require(try await world.library.transcript(for: World.id)).segments.flatMap { $0.words ?? [] }
        #expect(timed.map(\.text) == words.filter { $0.start < 55 }.map(\.text))
        #expect(timed.dropLast().allSatisfy { abs($0.end - $0.start - 0.88) < 1e-6 })
    }

    @Test func engineRunSaysWhatRan() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        let run = try #require(await world.library.saves.first).engineRun
        #expect(run == EngineRun(
            engine: .parakeetV3, engineLabel: "parakeet-v3", model: "model-parakeet-v3", modelRevision: "rev-1",
            requestedCompute: "cpuAndNeuralEngine", actualCompute: nil,
            deviceModel: "iPhone18,2", osVersion: "26.1", appVersion: "0.1 (1)",
            completedAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
    }

    @Test(arguments: [0.0, 10.0]) func silenceIsSavedAsAnEmptyTranscript(seconds: Double) async throws {
        let world = try World(seconds: seconds, words: [])
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.segments) == [[]])
    }

    // MARK: Refusals

    @Test func audioOnlyRecordingsAreRefused() async throws {
        let world = try World()
        try await world.add { $0.audioOnly = true }
        let queue = await world.launch()
        await #expect(throws: TranscriptionError.audioOnlyRecording) { try await queue.enqueue(World.id, request: World.request) }
        #expect(world.jobFolders.isEmpty)
        #expect(await world.library.status(World.id) == .failed(code: "NONE", message: nil))
    }

    @Test func whatCanNeverRunIsRefusedAndChangesNothing() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch { $0.available = .unsupportedLanguage }
        await #expect(throws: TranscriptionError.engineUnavailable(.parakeetV3, .unsupportedLanguage)) {
            try await queue.enqueue(World.id, request: World.request)
        }
        await #expect(throws: TranscriptionError.self) {
            try await queue.enqueue(World.id, request: TranscriptionRequest(engine: EngineID(rawValue: "nope")))
        }
        #expect(world.jobFolders.isEmpty)
        #expect(await world.library.status(World.id) == .failed(code: "NONE", message: nil))
        #expect(world.log.events.isEmpty)
    }

    // MARK: Order, gate, engines

    @Test func oneJobAtATimeAndTheFirstEngineLeavesBeforeTheSecondLoads() async throws {
        let world = try World(seconds: 40)
        let second = RecordingID("20260101_130000")
        try await world.add()
        try await world.add(second)
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(second, request: TranscriptionRequest(engine: .appleSpeech, language: "en"))
        try await queue.wait(for: .completed)
        try await queue.wait(for: .completed, second)
        try await eventually("the gate is free") { await world.gate.holder == nil }

        let p = "parakeet-v3 gate:transcription", a = "apple-speech gate:transcription"
        #expect(world.log.events == [
            "prepare \(p)", "window \(p)", "window \(p)", "unload \(p)",
            "prepare \(a)", "window \(a)", "window \(a)", "unload \(a)",
        ])
        #expect(try await world.library.transcript(for: second)?.engineRun.engine == .appleSpeech)
    }

    @Test func theModelStaysLoadedBetweenJobsOfOneEngine() async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000")
        try await world.add()
        try await world.add(second)
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(second, request: World.request)
        await queue.setAppActive(true)
        try await queue.wait(for: .completed, second)
        #expect(world.log.count("prepare") == 1)
    }

    @Test func aBusyDeviceIsWaitedFor() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        let summary = try #require(await world.gate.tryAcquire(owner: "summary"))
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.deviceBusy))
        #expect(world.log.events.isEmpty)
        await world.gate.release(summary)
        try await queue.wait(for: .completed)
        try await eventually("the gate is free") { await world.gate.holder == nil }
    }

    // MARK: Availability

    @Test func aMissingModelIsWaitedForAndNoOtherEngineSteps() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.needsModelSetup))
        #expect(await world.library.status(World.id) == .pending)
        #expect(await world.gate.holder == nil)

        await world.engine.becomeReady()
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare apple") == 0 && world.log.count("window apple") == 0)
        #expect(await world.library.saves.map(\.engineRun.engine) == [.parakeetV3])
    }

    @Test func aJobWithoutAModelDoesNotHoldUpTheNext() async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000")
        try await world.add()
        try await world.add(second)
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(second, request: TranscriptionRequest(engine: .appleSpeech))
        try await queue.wait(for: .completed, second)
        #expect(await queue.jobState(for: World.id) == .waiting(.needsModelSetup))
    }

    @Test func aModelThatDisappearsWhileRunningIsWaitedForAtTheCheckpoint() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch { $0.behaviours = [1: .modelGone] }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.needsModelSetup))
        #expect(world.windowFiles == 1)
        await world.engine.becomeReady()
        try await queue.wait(for: .completed)
        #expect(try await world.library.transcript(for: World.id)?.wordTexts == world.words.map(\.text))
        #expect(await world.engine.offsets.count(where: { $0 == 0 }) == 1)
    }

    // MARK: On and off screen

    @Test func leavingTheAppPausesAfterTheWindow() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await queue.setAppActive(false) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.appNotActive))
        try await eventually("the window is finished") { world.windowFiles == 1 }
        #expect(await world.engine.offsets == [0])
        // A short pause keeps the model, and with it the gate.
        #expect(await world.gate.holder == "transcription")
        #expect(world.log.count("unload") == 0)

        await queue.setAppActive(true)
        try await queue.wait(for: .completed)
        let offsets = await world.engine.offsets
        #expect(offsets.count == 3 && Set(offsets).count == 3)
        #expect(world.log.count("prepare") == 1)
        #expect(try await world.library.transcript(for: World.id)?.wordTexts == world.words.map(\.text))
    }

    @Test func aLongPauseFreesTheModelAndKeepsTheCheckpoint() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await queue.setAppActive(false) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.appNotActive))
        world.time.isRunning = true
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(world.log.count("unload") == 1)
        world.time.isRunning = false
        await queue.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 3)
    }

    @Test func anErrorCausedByLeavingTheAppIsAPause() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure {
            $0.behaviours = [1: .fail]
            $0.beforeWindow = { if $0 == 1 { await queue.setAppActive(false) } }
        }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.appNotActive))
        await queue.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 4)
    }

    @Test func theOtherPolicyKeepsRunning() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch(active: false, policy: .continueWhenInactive)
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
    }

    @Test func aMemoryWarningFreesTheModelAndTheJobGoesOn() async throws {
        let world = try World()
        world.time.isRunning = true
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await queue.handleMemoryPressure() } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 3)
        #expect(world.log.events.prefix(4).map { $0.prefix(6) } == ["prepar", "window", "unload", "prepar"])
    }

    // MARK: Failures

    @Test func aPassingWindowErrorIsTriedAgain() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch { $0.behaviours = [1: .fail, 2: .invalidTime] }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 5)
        #expect(try await world.library.transcript(for: World.id)?.wordTexts == world.words.map(\.text))
    }

    @Test func triesAreBoundedAndTheEarlierTranscriptStays() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        let earlier = try await world.library.transcript(for: World.id)

        await world.engine.configure { $0.failsAlways = true }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.waitForFailure(TranscriptionFailureCode.engineFailed)
        #expect(await world.engine.offsets.count == 1 + 3)
        guard case .failed(TranscriptionFailureCode.engineFailed, let message?)? = await world.library.status(World.id) else {
            Issue.record("not failed in the library")
            return
        }
        #expect(!message.isEmpty)
        #expect(try await world.library.transcript(for: World.id) == earlier)
        #expect(FileManager.default.fileExists(atPath: world.library.file(World.id).path))
        #expect(world.jobFolders.isEmpty)
        try await eventually("the gate is free") { await world.gate.holder == nil }

        // Retry is a new request.
        await world.engine.configure { $0.failsAlways = false }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
    }

    @Test func aModelThatDoesNotLoadIsReported() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch { $0.prepareError = .loadFailed("scripted") }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.waitForFailure(TranscriptionFailureCode.modelLoadFailed)
        #expect(world.log.count("prepare") == 1 && world.log.count("window") == 0)
        #expect(world.log.count("prepare apple") == 0)
        try await eventually("the gate is free") { await world.gate.holder == nil }
    }

    @Test(arguments: [true, false]) func unreadableAudioIsReported(atOpen: Bool) async throws {
        let world = try World()
        if atOpen { world.decoder.fails = true } else { world.decoder.truncatedAt = 35 }
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.waitForFailure(TranscriptionFailureCode.audioUnreadable)
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(await world.library.saves.isEmpty)
    }

    @Test func aTranscriptThatCannotBeSavedIsAFailure() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        await world.library.setSaveBehaviour(.fail)
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.waitForFailure(TranscriptionFailureCode.saveFailed)
        #expect(world.jobFolders.isEmpty)
    }

    @Test(arguments: [true, false]) func aHungEngineDoesNotBlockTheQueue(whileLoading: Bool) async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000")
        try await world.add()
        try await world.add(second)
        let queue = await world.launch {
            if whileLoading { $0.prepareHangs = true } else { $0.behaviours = [0: .hangIgnoringCancel] }
        }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(second, request: TranscriptionRequest(engine: .appleSpeech))
        try await eventually("the engine is called") { world.log.count(whileLoading ? "prepare parakeet" : "window parakeet") == 1 }
        world.time.isRunning = true
        try await queue.waitForFailure(whileLoading ? TranscriptionFailureCode.modelLoadFailed : TranscriptionFailureCode.timeLimit)
        try await queue.wait(for: .completed, second)
        try await eventually("the gate is free") { await world.gate.holder == nil }
    }

    @Test func timeLimitsGrowWithTheAudio() {
        #expect(TranscriptionQueue.timeLimitSeconds(audioDuration: 60) == 3600)
        #expect(TranscriptionQueue.timeLimitSeconds(audioDuration: 1800) == 3600)
        #expect(TranscriptionQueue.timeLimitSeconds(audioDuration: 3 * 3600) == 6 * 3600)
        #expect(TranscriptionQueue.timeLimitSeconds(audioDuration: 40 * 3600) == 24 * 3600)
        #expect(TranscriptionQueue.timeLimitSeconds(audioDuration: .nan) == 3600)
    }

    // MARK: Cancel and replace

    @Test func cancellingARunningJobKeepsTheEarlierTranscript() async throws {
        let world = try World(seconds: 40)
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        let earlier = try await world.library.transcript(for: World.id)

        await world.engine.configure { $0.behaviours = [3: .hang] }
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("the second window runs") { await world.engine.offsets.count == 4 }
        await queue.cancel(World.id)
        guard case .failed(TranscriptionFailureCode.cancelled, _)? = await world.library.status(World.id) else {
            Issue.record("not cancelled in the library")
            return
        }
        #expect(try await world.library.transcript(for: World.id) == earlier)
        #expect(world.jobFolders.isEmpty)
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(await world.library.saves.count == 1)
    }

    @Test func cancellingWithoutAJobChangesNothing() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        await queue.cancel(World.id)
        #expect(await world.library.status(World.id) == .completed)
        #expect(await queue.jobState(for: World.id) == .completed)
    }

    @Test func askingWithAnotherEngineReplacesTheRunningJob() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch { $0.behaviours = [1: .hang] }
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("the second window runs") { await world.engine.offsets.count == 2 }
        // The same request again changes nothing.
        try await queue.enqueue(World.id, request: World.request)
        #expect(world.jobFolders.count == 1 && world.windowFiles == 1)

        try await queue.enqueue(World.id, request: TranscriptionRequest(engine: .appleSpeech))
        try await queue.wait(for: .completed)
        #expect(await world.library.saves.map(\.engineRun.engine) == [.appleSpeech])
        #expect(await world.other.offsets.count == 3)
        #expect(world.jobFolders.isEmpty)
    }
}
