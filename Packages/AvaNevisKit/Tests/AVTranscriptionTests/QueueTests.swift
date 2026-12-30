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
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed, second)
        #expect(world.log.count("prepare") == 1)
    }

    @Test func aBusyDeviceIsWaitedFor() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        let summary = try #require(await world.gate.occupy())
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

    @Test func setupIsNoticedAlsoAfterTheSignalsEndedOnce() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch { $0.available = .needsSetup }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.needsModelSetup))
        try await eventually("the queue listens") { await queue.setupObserverCount == 1 }
        // The queue may not have reached the stream yet, so end it until it is seen.
        try await eventually("the listener is gone") {
            await world.engine.endSignals()
            return await queue.setupObserverCount == 0
        }
        // The queue looks at the job again, and has to listen again.
        await world.desk.setAppActive(false)
        await world.desk.setAppActive(true)
        try await eventually("the queue listens again") { await queue.setupObserverCount == 1 }
        await world.engine.becomeReady()
        try await queue.wait(for: .completed)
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
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await world.desk.setAppActive(false) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.appNotActive))
        try await eventually("the window is finished") { world.windowFiles == 1 }
        #expect(await world.engine.offsets == [0])
        // A short pause keeps the model, and with it the gate.
        #expect(await world.gate.holder == "transcription")
        #expect(world.log.count("unload") == 0)

        await world.desk.setAppActive(true)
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
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await world.desk.setAppActive(false) } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.appNotActive))
        world.time.isRunning = true
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(world.log.count("unload") == 1)
        world.time.isRunning = false
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 3)
    }

    @Test func anErrorCausedByLeavingTheAppIsAPause() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure {
            $0.behaviours = [1: .fail]
            $0.beforeWindow = { if $0 == 1 { await world.desk.setAppActive(false) } }
        }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.appNotActive))
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 4)
    }

    @Test func aMemoryWarningFreesTheModelAndTheJobGoesOn() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await world.desk.memoryWarning() } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 3)
        #expect(world.log.events.prefix(4).map { $0.prefix(6) } == ["prepar", "window", "unload", "prepar"])
    }

    @Test(arguments: [true, false]) func leavingTheAppDuringThePreparationsLoadsNothing(early: Bool) async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        let leave: @Sendable () async -> Void = { await world.desk.setAppActive(false) }
        await world.engine.configure { if early { $0.beforeIdentity = leave } else { $0.beforeLoadKey = leave } }
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("the job was looked at") { await queue.jobState(for: World.id) != .waiting(.queued) }
        try await queue.wait(for: .waiting(.appNotActive))
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(world.log.events.isEmpty)

        await world.engine.configure { $0.beforeIdentity = nil; $0.beforeLoadKey = nil }
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
    }

    /// Nothing is handed to the model for a job that is gone, or while the app is off screen.
    @Test(arguments: [true, false]) func whatChangesWhileTheSoundIsReadKeepsTheModelIdle(cancelled: Bool) async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let changed = DispatchSemaphore(value: 0), change = OnceBox()
        world.decoder.whileReading = {
            guard let work = change.take() else { return }
            Task { await work(); changed.signal() }
            changed.wait()
        }
        let queue = await world.launch()
        change.set { if cancelled { await queue.cancel(World.id) } else { await world.desk.setAppActive(false) } }
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("it has stopped") {
            guard change.isTaken else { return false }
            // Off screen the model stays for a moment.
            return cancelled ? await world.gate.holder == nil : await queue.jobState(for: World.id) == .waiting(.appNotActive)
        }
        #expect(await world.engine.offsets.isEmpty)
    }

    @Test func aMemoryWarningDuringALoadCountsAfterTheFirstWindow() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure { engine in
            engine.duringPrepare = { [log = engine.log] in if log.count("prepare") == 1 { await world.desk.memoryWarning() } }
        }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(world.log.events.prefix(4).map { $0.prefix(6) } == ["prepar", "window", "unload", "prepar"])
        #expect(await world.engine.offsets.count == 3)
    }

    @Test func aMemoryWarningBeforeALoadDoesNotCostASecondLoad() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch()
        await world.engine.configure { $0.beforeIdentity = { await world.desk.memoryWarning() } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare") == 1)
    }

    @Test func aMemoryWarningInTheLastWindowFreesTheModelBeforeTheNextJob() async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000")
        try await world.add()
        try await world.add(second)
        let queue = await world.launch(active: false)
        await world.engine.configure { $0.beforeWindow = { if $0 == 0 { await world.desk.memoryWarning() } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(second, request: World.request)
        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed, second)
        #expect(world.log.events.prefix(4).map { $0.prefix(6) } == ["prepar", "window", "unload", "prepar"])
    }

    @Test func aMemoryWarningWithoutAModelDoesNothing() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch()
        await world.desk.memoryWarning()
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare") == 1)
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
        // The sentence is for people. The error is there for whoever asks.
        #expect(!message.isEmpty && !message.contains("windowFailed"))
        #expect(await queue.failureDetail(for: World.id)?.contains("windowFailed") == true)
        #expect(try await world.library.transcript(for: World.id) == earlier)
        #expect(FileManager.default.fileExists(atPath: world.library.file(World.id).path))
        #expect(world.jobFolders.isEmpty)
        try await eventually("the gate is free") { await world.gate.holder == nil }

        // Retry is a new request.
        await world.engine.configure { $0.failsAlways = false }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await queue.failureDetail(for: World.id) == nil)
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
        // The finished transcript stays. Asked for again, it is only saved.
        #expect(world.jobFolders.count == 1 && world.jobFolders.allSatisfy(BuildSeven.reads))
        await world.library.setSaveBehaviour(.normal)
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 1)
        #expect(await world.library.saves.map(\.wordTexts) == [world.words.map(\.text)])
        #expect(world.jobFolders.isEmpty)
    }

    /// Nor does the library take the failure: then it is told later, and the text stays all the same.
    @Test(arguments: [false, true]) func aFullDiskThatTakesNothingAtAll(isDismissed: Bool) async throws {
        let world = try World(seconds: 10)
        try await world.add()
        await world.library.setSaveBehaviour(.fail)
        await world.library.setRefusesFailures(true)
        let queue = await world.launch()
        try await queue.enqueue(World.id, request: World.request)
        let job = try #require(world.jobFolders.first.flatMap { UUID(uuidString: $0.lastPathComponent) })
        try await queue.waitForFailure(TranscriptionFailureCode.saveFailed)
        if isDismissed {
            #expect(await queue.discard(WorkTicket(id: WorkJobID(rawValue: job), recordingID: World.id, kind: .transcription, origin: .person)))
        }
        #expect(world.jobFolders.count == 1)
        await world.library.setRefusesFailures(false)
        await world.library.setSaveBehaviour(.normal)
        let next = await world.launch()
        await next.resumePending()
        guard case .failed(TranscriptionFailureCode.saveFailed, _)? = await world.library.status(World.id) else {
            Issue.record("the library was not told")
            return
        }
        #expect(world.jobFolders.count == (isDismissed ? 0 : 1))
        try await next.enqueue(World.id, request: World.request)
        try await next.wait(for: .completed)
        #expect(await world.engine.offsets.count == (isDismissed ? 1 : 0))
        #expect(world.jobFolders.isEmpty)
    }

    enum HungCall: CaseIterable, Sendable { case load, window, unload }

    /// Its model may still be in memory, so nothing else may load. The jobs behind
    /// it say that they wait, and go on when the call comes back.
    @Test(arguments: HungCall.allCases) func nothingLoadsBesideAHungEngine(call: HungCall) async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000"), third = RecordingID("20260101_140000")
        for id in [World.id, second, third] { try await world.add(id) }
        let queue = await world.launch {
            switch call {
            case .load: $0.prepareHangs = true
            case .window: $0.behaviours = [0: .hangIgnoringCancel]
            case .unload: $0.unloadHangs = true
            }
        }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.enqueue(second, request: TranscriptionRequest(engine: .appleSpeech))
        try await eventually("the engine is called") {
            world.log.count(["load": "prepare", "window": "window", "unload": "unload"]["\(call)"]! + " parakeet") == 1
        }
        world.time.isRunning = true
        switch call {
        case .load: try await queue.waitForFailure(TranscriptionFailureCode.modelLoadFailed)
        case .window: try await queue.waitForFailure(TranscriptionFailureCode.timeLimit)
        case .unload: try await queue.wait(for: .completed)
        }
        try await queue.wait(for: .waiting(.deviceBusy), second)
        // Also not the same engine again.
        try await queue.enqueue(third, request: World.request)
        try await queue.wait(for: .waiting(.deviceBusy), third)
        #expect(world.log.count("prepare") == 1)
        #expect(await world.gate.holder == "transcription")
        #expect(await world.library.status(second) == .pending)

        await world.engine.endHangs()
        try await queue.wait(for: .completed, second)
        try await queue.wait(for: .completed, third)
        try await eventually("the gate is free") { await world.gate.holder == nil }
        let events = world.log.events.map { $0.split(separator: " ").prefix(2).joined(separator: " ") }
        let unloaded = try #require(events.firstIndex(of: "unload parakeet-v3"))
        #expect(unloaded < (try #require(events.firstIndex(of: "prepare apple-speech"))))
    }

    @Test func aJobBehindAHungEngineCanBeCancelledAndSurvivesARelaunch() async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000"), third = RecordingID("20260101_140000")
        for id in [World.id, second, third] { try await world.add(id) }
        let queue = await world.launch { $0.prepareHangs = true }
        for id in [World.id, second, third] { try await queue.enqueue(id, request: World.request) }
        try await eventually("the engine is called") { world.log.count("prepare") == 1 }
        world.time.isRunning = true
        try await queue.wait(for: .waiting(.deviceBusy), second)
        await queue.cancel(second)
        try await queue.waitForFailure(TranscriptionFailureCode.cancelled, second)

        let next = await world.launch()
        await next.resumePending()
        try await next.wait(for: .completed, third)
        #expect(await next.jobState(for: second) == nil)
    }

    @Test func aCallWithoutTimeLeftNeverStarts() async throws {
        let log = EventLog()
        await #expect(throws: TimeLimitExceeded.self) {
            try await BoundedCall(limit: 0).run(sleep: { _ in }) { log.add("started") }
        }
        // Long enough for a task that was started by mistake.
        for _ in 0..<200 { await Task.yield() }
        #expect(log.events.isEmpty)
    }

    /// iOS froze the app for 44 minutes in the middle of a call. That is one look at the time, whatever
    /// the clock says, so a limit of two is not used up and the result counts.
    @Test func aFreezeDoesNotUseUpTheLimit() async throws {
        let wakes = AsyncStream<Void>.makeStream()
        let call = BoundedCall(limit: 2)
        let looks = Counter()
        let result = try await call.run(sleep: { _ in
            guard await looks.next() > 1 else { return }
            wakes.continuation.yield()
            try await Task.sleep(for: .seconds(3_600))
        }) {
            for await _ in wakes.stream { break }
            return "text"
        }
        #expect(result == "text" && call.secondsUsed == 1)
    }

    private actor Counter {
        private var count = 0
        func next() -> Int {
            count += 1
            return count
        }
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

    @Test func anotherEngineIsReportedAlsoWhileTheJobOnlyWaits() async throws {
        let world = try World(seconds: 10)
        let second = RecordingID("20260101_130000")
        try await world.add()
        try await world.add(second)
        let queue = await world.launch { $0.behaviours = [0: .hangIgnoringCancel] }
        let updates = await queue.jobUpdates()
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("the first job runs") { await world.engine.offsets.count == 1 }
        try await queue.enqueue(second, request: World.request)
        try await queue.enqueue(second, request: TranscriptionRequest(engine: .appleSpeech))
        await world.engine.endHangs()
        try await queue.wait(for: .completed, second)
        var queued: [EngineID] = []
        for await update in updates where update.recordingID == second {
            if update.state == .waiting(.queued) { queued.append(update.engine) }
            if update.state == .completed { break }
        }
        #expect(queued == [.parakeetV3, .appleSpeech])
    }
}
