@testable import AVCore
import Foundation
import Synchronization
import Testing
@testable import AVWork

/// The rules of the order, one after the other, with services that do nothing but keep to them.
@Suite(.timeLimit(.minutes(3))) struct WorkQueueTests {
    private let world: Installation
    private let a = RecordingID("a"), b = RecordingID("b"), c = RecordingID("c")

    init() throws {
        world = try Installation()
        world.add(a, b, c)
    }

    /// Recordings that have a transcript already.
    private func transcribed(_ ids: RecordingID...) {
        for id in ids { world.change { $0.saved.append(.init(kind: .transcription, recording: id, job: WorkJobID())) } }
    }

    private func add(_ kind: WorkKind, _ id: RecordingID, _ launch: Launch, _ origin: WorkOrigin = .person) async -> WorkJobID {
        await launch.queue.add(kind, for: id, WorkRequest(), origin: origin)
    }

    private func order(_ launch: Launch) async -> [WorkJobID] { await launch.queue.snapshot().jobs.map(\.id) }

    // MARK: One at a time, in order

    @Test func allThreeKindsOneAfterTheOther() async throws {
        // All are asked for before the first can end.
        let launch = await Launch(world, active: false, wantsSpeakers: true)
        let first = await launch.transcribe(a), second = await launch.transcribe(b)
        let summary = await add(.summary, a, launch)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        let state = world.state
        #expect(state.results(.transcription, of: a).map(\.job) == [first] && state.results(.transcription, of: b).map(\.job) == [second])
        #expect(state.results(.summary, of: a).map(\.job) == [summary])
        // Unasked, in the place of the summary that waits for them.
        #expect(state.saved.map(\.kind) == [.transcription, .transcription, .speakers, .summary, .speakers])
        #expect(world.meter.highest == 1)
        #expect(world.files.isEmpty && state.transcriptions.isEmpty)
    }

    @Test func aModelStaysForTheNextJobOfItsKindOnly() async throws {
        transcribed(c)
        let launch = await Launch(world, active: false)
        await launch.transcribe(a)
        await launch.transcribe(b)
        _ = await add(.summary, c, launch)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.meter.events.filter { $0.hasPrefix("load") || $0.hasPrefix("close") } == [
            "load transcription", "close transcription", "load summary", "close summary",
        ])
    }

    /// The first that waits for the model that is being prepared says so, and a long list is not put
    /// in order once more for each of its jobs.
    @Test func aLongListIsPutInOrderAsOftenAsAShortOneWhileAModelIsPrepared() async throws {
        let launch = await Launch(world, starts: false)
        await launch.transcription.set { $0.isUnprepared = true; $0.holdsLoading = true }
        await launch.queue.start()
        try await eventually("it is prepared") { await launch.queue.snapshot().isPreparingModel }

        let first = await launch.transcribe(a)
        try await eventually("its row says so") { await launch.state(first) == .preparing }
        let short = await launch.queue.timesSortedForASnapshot()
        #expect(short == 1)

        var others: [WorkJobID] = []
        for number in 0..<20 {
            let id = RecordingID("other \(number)")
            world.add(id)
            others.append(await launch.transcribe(id))
        }
        try await eventually("all have an answer") {
            await launch.queue.snapshot().jobs.allSatisfy { $0.state == ($0.id == first ? .preparing : .waiting(.turn)) }
        }
        #expect(await order(launch) == [first] + others)
        #expect(await launch.queue.timesSortedForASnapshot() == short)

        await launch.transcription.set { $0.holdsLoading = false }
        try await launch.isDone()
    }

    @Test func doNextLetsTheRunningPieceEnd() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let running = await launch.transcribe(a), next = await launch.transcribe(b), last = await launch.transcribe(c)
        try await launch.runs(running)
        var jobs = await launch.queue.snapshot().jobs
        #expect(jobs.map(\.isNext) == [false, true, false] && jobs.map(\.canDoNext) == [false, false, true])
        // Not offered, and it changes nothing: the running one goes on.
        try await launch.queue.doNext(next)
        try await launch.queue.doNext(running)
        #expect(await order(launch) == [running, next, last])

        try await launch.queue.doNext(last)
        jobs = await launch.queue.snapshot().jobs
        #expect(jobs.map(\.id) == [running, last, next])
        #expect(jobs[0].state == .running(fraction: 0))
        await launch.transcription.set { $0.isHeld = false }
        try await launch.isDone()
        #expect(world.meter.events.filter { $0.hasPrefix("transcription") } == [
            "transcription a 0", "transcription c 0", "transcription c 1", "transcription c 2",
            "transcription a 1", "transcription a 2", "transcription b 0", "transcription b 1", "transcription b 2",
        ])
    }

    /// Speakers have no pieces: whoever comes first now waits until they are found.
    @Test func speakersAreFoundCompletelyBeforeAnotherGoesFirst() async throws {
        transcribed(a, b)
        let launch = await Launch(world)
        await launch.speakers.set { $0.isHeld = true }
        let speakers = await add(.speakers, a, launch)
        try await launch.runs(speakers)
        let other = await launch.transcribe(c), summary = await add(.summary, b, launch)
        try await launch.queue.doNext(summary)
        await launch.speakers.set { $0.isHeld = false }
        try await launch.isDone()
        #expect(world.state.saved.suffix(3).map(\.job) == [speakers, summary, other])
        #expect(await launch.speakers.interruptions.isEmpty)
    }

    // MARK: Pause, cancel

    @Test func aPauseWorksAtTheEndOfThePieceAndOnlyThePersonEndsIt() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let paused = await launch.transcribe(a), other = await launch.transcribe(b)
        try await launch.runs(paused)
        try await launch.queue.pause(paused)
        #expect(await launch.job(paused)?.isPausing == true)
        #expect(await launch.job(paused)?.canPause == false)
        await launch.transcription.set { $0.isHeld = false }
        try await eventually("the other is done") { await launch.job(other) == nil }
        #expect(await launch.state(paused) == .waiting(.paused))
        #expect(await launch.job(paused)?.savedFraction == 1.0 / 3)
        #expect(world.state.transcriptions[paused]?.pieces == 1)

        let second = await Launch(world)
        #expect(await second.state(paused) == .waiting(.paused))
        try await second.queue.resume(paused)
        try await second.isDone()
        #expect(world.state.results(.transcription, of: a).count == 1)
        #expect(world.meter.events.count { $0 == "transcription a 0" } == 1)
    }

    @Test func pausedSpeakersStopAtOnceAndKeepTheirPlace() async throws {
        transcribed(a, b)
        let launch = await Launch(world)
        await launch.speakers.set { $0.isHeld = true }
        let first = await add(.speakers, a, launch), second = await add(.speakers, b, launch)
        try await launch.runs(first)
        #expect(await launch.job(first)?.pauseLosesProgress == true)
        try await launch.queue.pause(first)
        try await launch.runs(second)
        #expect(await launch.speakers.interruptions == [.paused])
        #expect(await order(launch) == [second, first])
        try await launch.queue.resume(first)
        await launch.speakers.set { $0.isHeld = false }
        try await launch.isDone()
        #expect(world.state.results(.speakers, of: a).count == 1)
    }

    @Test(arguments: WorkKind.allCases) func aCancelDropsTheJobAndNothingElse(_ kind: WorkKind) async throws {
        if kind != .transcription { transcribed(a) }
        let launch = await Launch(world), performer = launch.performers[kind.rawValue]
        let endings = await launch.queue.endings()
        await performer.set { $0.isHeld = true }
        let job = kind == .transcription ? await launch.transcribe(a) : await add(kind, a, launch)
        try await launch.runs(job)
        let before = world.state.saved
        try await launch.queue.cancel(job)
        #expect(await launch.job(job) == nil)
        await #expect(throws: WorkQueueError.notThere) { try await launch.queue.cancel(job) }
        try await launch.isDone()
        #expect(world.state.saved == before && world.files.isEmpty && world.state.pieces.isEmpty)
        var news = endings.makeAsyncIterator()
        #expect(await news.next()?.result == .cancelled)
    }

    // MARK: One recording, one direction

    @Test func aSummaryAskedBeforeItsTranscriptWaitsForAll() async throws {
        let launch = await Launch(world, active: false, wantsSpeakers: true)
        let summary = await add(.summary, a, launch), transcription = await launch.transcribe(a)
        #expect(await launch.job(summary)?.canDoNext == false)
        try await eventually("it waits") { await launch.queue.snapshot().jobs.first { $0.id == transcription }?.isNext == true }
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.saved.map(\.kind) == [.transcription, .speakers, .summary])
    }

    @Test func anEarlierJobThatCannotGoOnHoldsOnlyWithoutAnyTranscript() async throws {
        transcribed(b)
        let launch = await Launch(world, active: false)
        await launch.transcription.set { $0.answer = .missing(Installation.modelID) }
        let first = await launch.transcribe(a), again = await launch.transcribe(b)
        let held = await add(.summary, a, launch), free = await add(.summary, b, launch), labels = await add(.speakers, b, launch)
        await launch.queue.setAppActive(true)
        try await eventually("the free one is done") { await launch.job(free) == nil }
        #expect(await launch.state(held) == .waiting(.needs(.transcription)))
        try await launch.waits(first, .needsModel(Installation.modelID))
        // The library labels no transcript that is about to be replaced.
        #expect(await launch.state(labels) == .waiting(.needs(.transcription)))

        // Ready, and paused by the person: the same.
        try await launch.queue.pause(first)
        try await launch.queue.pause(again)
        await launch.transcription.become(.ready)
        let second = await add(.summary, b, launch)
        try await eventually("the second is done") { await launch.job(second) == nil }
        #expect(await launch.state(held) == .waiting(.needs(.transcription)))

        try await launch.queue.cancel(again)
        try await eventually("the speakers are found") { await launch.job(labels) == nil }
        // No transcript in the end: it says so.
        try await launch.queue.cancel(first)
        try await eventually("it failed") { if case .failed(let why)? = await launch.state(held) { why.code == "NO_TRANSCRIPT" } else { false } }
    }

    @Test func aRunningSummaryWaitsForANewTranscript() async throws {
        transcribed(a)
        let launch = await Launch(world)
        await launch.summary.set { $0.isHeld = true }
        let summary = await add(.summary, a, launch)
        try await launch.runs(summary)
        await launch.transcribe(a)
        await launch.summary.set { $0.isHeld = false }
        try await launch.isDone()
        #expect(world.state.saved.dropFirst().map(\.kind) == [.transcription, .summary])
        #expect(world.meter.events.contains("summary a 0"))
        #expect(world.meter.highest == 1)
    }

    // MARK: Speakers unasked

    @Test func speakersOnlyOnceAndNotWithoutTheirModel() async throws {
        let launch = await Launch(world, wantsSpeakers: true)
        await launch.speakers.set { $0.answer = .checking }
        await launch.transcribe(a)
        try await eventually("it waits for the check") {
            await launch.queue.snapshot().jobs.contains { $0.kind == .speakers && $0.origin == .automatic && $0.state == .waiting(.checkingModel) }
        }
        // Told twice, as after a kill in between.
        #expect(await launch.queue.transcriptWasSaved(for: a))
        #expect(await launch.queue.snapshot().jobs.count == 1)
        let endings = await launch.queue.endings()
        await launch.speakers.become(.missing(nil))
        try await launch.isDone()
        #expect(await launch.queue.snapshot().jobs.isEmpty)
        #expect(world.files.isEmpty && world.state.results(.speakers, of: a).isEmpty)
        // Without a word. The next ending is of another job.
        await launch.speakers.set { $0.isWanted = false }
        let next = await launch.transcribe(b)
        var news = endings.makeAsyncIterator()
        #expect(await news.next()?.job.id == next)
    }

    @Test func aSettingTurnedOffMeanwhileOrANewStart() async throws {
        let launch = await Launch(world, wantsSpeakers: true)
        await launch.speakers.set { $0.answer = .checking }
        await launch.transcribe(a)
        try await eventually("it waits") { await launch.queue.job(.speakers, for: a) != nil }
        // Over a restart too, and then the check ends well.
        let second = await Launch(world, wantsSpeakers: true)
        try await second.isDone()
        #expect(world.state.results(.speakers, of: a).count == 1)

        await second.speakers.set { $0.answer = .checking }
        await second.transcribe(b)
        try await eventually("it waits") { await second.queue.job(.speakers, for: b) != nil }
        let asked = await add(.speakers, c, second)
        await second.speakers.set { $0.isWanted = false }
        await second.speakers.become(.missing(nil))
        try await eventually("it went") { await second.queue.job(.speakers, for: b) == nil }
        // What a person asked for waits, with the reason.
        try await second.waits(asked, .needsModel(nil))
    }

    @Test func aSpeakersJobThatCannotBeWrittenKeepsTheTranscription() async throws {
        let launch = await Launch(world, wantsSpeakers: true)
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(a)
        try await launch.runs(job)
        world.isFull = true
        await launch.transcription.set { $0.isHeld = false }
        try await eventually("it is saved") { await launch.state(job) == .saving }
        // Saved once, holds nobody up, and is not run again.
        await launch.transcribe(b)
        try await eventually("b is saved") { world.state.results(.transcription, of: b).count == 1 }
        #expect(world.state.transcriptions[job] != nil && world.state.results(.transcription, of: a).count == 1)
        #expect(world.state.results(.speakers, of: a).isEmpty)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await launch.transcription.performed.filter { $0 == job }.count == 1)

        world.isFull = false
        await launch.transcription.finishSaved(SavedTranscription(id: job, recordingID: a, sequence: 1))
        try await eventually("speakers are found") { world.state.results(.speakers, of: a).count == 1 }
        #expect(world.state.results(.transcription, of: a).count == 1 && world.state.transcriptions[job] == nil)
    }

    /// The app opens with a saved job, and what it needs is still looked up.
    @Test func noModelIsPreparedAheadOfAJobThatIsStillAskedAbout() async throws {
        let first = await Launch(world)
        await first.transcribe(a)
        try await first.isDone()
        await first.speakers.set { $0.answer = .checking }
        let job = await add(.speakers, a, first)
        try await first.waits(job, .checkingModel)

        let second = await Launch(world, starts: false)
        await second.speakers.set { $0.holdsAnswer = true }
        await second.transcription.set { $0.isUnprepared = true }
        let before = world.meter.events.count
        await second.queue.start()
        await second.queue.readinessChanged(.transcription)
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.meter.events.count == before)
        await second.speakers.set { $0.holdsAnswer = false }
        try await eventually("it is prepared after it") { await !second.transcription.isUnprepared }
        try await second.isDone()
        #expect(world.meter.events.dropFirst(before).first == "load speakers")
    }

    /// The model of a job came while the app was left. The old answer is no reason to go ahead of it.
    @Test func noModelIsPreparedAheadOfAJobThatIsAskedAboutAgain() async throws {
        let launch = await Launch(world)
        await launch.transcribe(a)
        try await launch.isDone()
        await launch.speakers.set { $0.answer = .missing(nil) }
        try await launch.waits(await add(.speakers, a, launch), .needsModel(nil))
        await launch.queue.setAppActive(false)
        await launch.speakers.set { ($0.answer, $0.holdsAnswer) = (.ready, true) }
        await launch.transcription.set { $0.isUnprepared = true }
        let before = world.meter.events.count
        await launch.queue.setAppActive(true)
        await launch.queue.readinessChanged(.transcription)
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.meter.events.count == before)
        await launch.speakers.set { $0.holdsAnswer = false }
        try await eventually("it is prepared after it") { await !launch.transcription.isUnprepared }
        try await launch.isDone()
        #expect(world.meter.events.dropFirst(before).first == "load speakers")
    }

    // MARK: What holds back all of them

    @Test(arguments: WorkKind.allCases) func aRecordingGoesFirst(_ kind: WorkKind) async throws {
        if kind != .transcription { transcribed(a) }
        let launch = await Launch(world), performer = launch.performers[kind.rawValue]
        await performer.set { $0.isHeld = true }
        let job = kind == .transcription ? await launch.transcribe(a) : await add(kind, a, launch)
        try await launch.runs(job)
        await launch.queue.setRecording(true)
        let later = await launch.transcribe(b)
        if kind == .transcription {
            // The window of 30 s is finished and saved.
            #expect(await performer.interruptions.isEmpty)
            await performer.set { $0.isHeld = false }
        } else {
            #expect(await performer.interruptions == [.recording])
        }
        try await launch.waits(job, .recording)
        try await eventually("the model is gone") { await world.gate.holder == nil && world.meter.isEmpty }
        #expect(await launch.state(later) == .waiting(.recording))
        if kind == .transcription { #expect(world.state.transcriptions[job]?.pieces == 1) }
        let events = world.meter.events
        await performer.set { $0.isHeld = false }
        await launch.queue.readinessChanged(kind)
        #expect(world.meter.events == events)

        await launch.queue.setRecording(false)
        try await launch.isDone()
        #expect(world.state.results(kind, of: a).count { $0.job == job } == 1)
        #expect(world.meter.highest == 1)
    }

    /// The step has not noticed yet, and everything is well again: then a second recording begins.
    @Test func aStepIsToldEachTime() async throws {
        transcribed(a)
        let launch = await Launch(world)
        await launch.speakers.set { $0.holdsLoading = true }
        let job = await add(.speakers, a, launch)
        try await eventually("it loads") { world.meter.events == ["load speakers"] }
        for isRecording in [true, false, true] { await launch.queue.setRecording(isRecording) }
        #expect(await launch.speakers.interruptions.filter { $0 == .recording }.count == 2)
        await launch.speakers.set { $0.holdsLoading = false }
        await launch.queue.setRecording(false)
        try await launch.isDone()
        #expect(world.state.results(.speakers, of: a).map(\.job) == [job])
    }

    enum Held: CaseIterable { case nothing, loading, piece }

    /// The recorder says so before the order hears of it, and the start then fails: the order never
    /// does. Nothing is admitted meanwhile, nobody asks again and again, and it goes on by itself.
    @Test(arguments: WorkKind.allCases, Held.allCases) func aRecordingThatOnlyTheGateKnowsOf(_ kind: WorkKind, _ held: Held) async throws {
        if kind != .transcription { transcribed(a, b) }
        let launch = await Launch(world), performer = launch.performers[kind.rawValue], flag = world.gate.recording
        func add(_ id: RecordingID) async -> WorkJobID { kind == .transcription ? await launch.transcribe(id) : await self.add(kind, id, launch) }
        if held == .nothing { flag.set(true) }
        await performer.set { $0.holdsLoading = held == .loading; $0.isHeld = held == .piece }
        let first = await add(a), second = await add(b)
        if held != .nothing {
            try await eventually("it loads") { world.meter.events.first == "load \(kind)" }
            if held == .piece { try await launch.runs(first) }
            flag.set(true)
        }
        // Any other news, and the order knows why too. What must not be finished stops.
        await launch.queue.setLowPower(true)
        await performer.set { $0.holdsLoading = false; $0.isHeld = false }
        for id in [first, second] { try await launch.waits(id, .recording) }
        try await eventually("the model is gone") { await world.gate.holder == nil && world.meter.isEmpty }
        let events = world.meter.events, turns = await performer.performed.count
        #expect(events.count { $0.hasPrefix("load") } == (held == .nothing ? 0 : 1))
        for _ in 0..<500 { await Task.yield() }
        #expect(world.meter.events == events)
        #expect(await performer.performed.count == turns && turns <= 1)

        flag.set(false)
        try await launch.isDone()
        for id in [a, b] { #expect(world.state.results(kind, of: id).count == 1) }
        #expect(world.meter.highest == 1)
    }

    /// The gate is told of the end first, and the order later: nothing runs before both are.
    @Test func theEndOfARecordingIsToldTwice() async throws {
        transcribed(a)
        let launch = await Launch(world), flag = world.gate.recording
        flag.set(true)
        await launch.queue.setRecording(true)
        let job = await add(.summary, a, launch)
        try await launch.waits(job, .recording)
        flag.set(false)
        for _ in 0..<200 { await Task.yield() }
        #expect(await launch.state(job) == .waiting(.recording) && world.meter.events.isEmpty)
        await launch.queue.setRecording(false)
        try await launch.isDone()
        #expect(world.state.results(.summary, of: a).count == 1)
    }

    /// Short recordings without end, seen by nobody but the gate.
    @Test func manyFailedStartsLoseNothing() async throws {
        transcribed(a, b)
        let launch = await Launch(world, wantsSpeakers: true), flag = world.gate.recording
        let c = RecordingID("c"), first = await launch.transcribe(c)
        for id in [a, b] { _ = await add(.summary, id, launch) }
        for number in 0..<300 {
            flag.set(number.isMultiple(of: 2))
            if number.isMultiple(of: 7) { try await Task.sleep(for: .microseconds(200)) } else { await Task.yield() }
        }
        try await launch.isDone()
        #expect(world.state.results(.transcription, of: c).map(\.job) == [first])
        #expect(world.state.results(.speakers, of: c).count == 1)
        for id in [a, b] { #expect(world.state.results(.summary, of: id).count == 1) }
        #expect(world.meter.highest == 1)
    }

    /// The step goes on after the first reason, and may not after the second.
    @Test func aStepIsToldOfANewReason() async throws {
        transcribed(a)
        let launch = await Launch(world)
        await launch.summary.set { $0.holdsLoading = true; $0.isDeaf = true }
        let job = await add(.summary, a, launch)
        try await eventually("it loads") { world.meter.events == ["load summary"] }
        await launch.queue.setAppActive(false)
        await launch.queue.setLowPower(true)
        #expect(await launch.summary.interruptions == [.leftApp])
        await launch.queue.setRecording(true)
        await launch.queue.setLowPower(false)
        #expect(await launch.summary.interruptions == [.leftApp, .recording])
        await launch.summary.set { $0.holdsLoading = false }
        await launch.queue.setRecording(false)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.results(.summary, of: a).map(\.job) == [job])
    }

    @Test func greatHeatIsLookedAtEveryTenSeconds() async throws {
        transcribed(a, b)
        let launch = await Launch(world)
        await launch.speakers.set { $0.isHeld = true }
        let speakers = await add(.speakers, a, launch), summary = await add(.summary, b, launch)
        try await launch.runs(speakers)
        world.isHot = true
        try await eventually("a look is planned") { world.clock.sleepers == [WorkQueue.coolingPause] }
        world.clock.pass()
        try await launch.waits(speakers, .tooHot)
        #expect(await launch.speakers.interruptions == [.tooHot])
        // It lost its progress, so it goes to the back.
        #expect(await order(launch) == [summary, speakers])
        try await eventually("the model is gone") { world.meter.isEmpty }
        await launch.queue.continueInLowPower()
        try await launch.waits(summary, .tooHot)

        world.coolsUnnoticed()
        await launch.speakers.set { $0.isHeld = false }
        try await eventually("a look is planned") { !world.clock.sleepers.isEmpty }
        world.clock.pass()
        try await launch.isDone()
        #expect(world.state.saved.suffix(2).map(\.job) == [summary, speakers])
    }

    /// No time passes on the hand clock here: only the word of the system wakes the queue.
    @Test func theSystemSaysThatTheHeatChangedAndACoolDeviceIsNotLookedAt() async throws {
        transcribed(a)
        let launch = await Launch(world)
        await launch.speakers.set { $0.isHeld = true }
        let speakers = await add(.speakers, a, launch)
        try await launch.runs(speakers)
        for _ in 0..<50 { await Task.yield() }
        #expect(world.clock.sleepers.isEmpty)

        world.isHot = true
        try await launch.waits(speakers, .tooHot)
        #expect(await launch.speakers.interruptions == [.tooHot])

        await launch.speakers.set { $0.isHeld = false }
        world.isHot = false
        try await eventually("it goes on") { world.state.results(.speakers, of: a).map(\.job) == [speakers] }
        try await launch.isDone()
    }

    @Test func theQueueListensForHeatAsLongAsItIsThereAndListeningDoesNotKeepIt() async throws {
        let center = CountingCenter()
        var queue: WorkQueue? = WorkQueue(
            gate: world.gate, store: world.store, recording: { _ in .gone }, isTooHot: { false }, heatNotices: center
        )
        await queue?.start()
        await queue?.start()
        #expect(center.listeners == 1)

        weak let gone = queue
        queue = nil
        try await eventually("nobody listens any more") { gone == nil && center.listeners == 0 }
    }

    @Test func leavingTheAppAndLowPower() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(a)
        try await launch.runs(job)
        await launch.queue.setLowPower(true)
        // Only off screen.
        #expect(await launch.state(job) == .running(fraction: 0))
        await launch.queue.setAppActive(false)
        await launch.transcription.set { $0.isHeld = false }
        try await launch.waits(job, .lowPower)
        await launch.queue.continueInLowPower()
        #expect(await launch.state(job) == .waiting(.leftApp))
        #expect(await launch.queue.snapshot().allowsLowPower)

        // A quick look elsewhere costs no new load. A long one frees the model.
        #expect(!world.meter.isEmpty)
        try await eventually("a pause is planned") { world.clock.sleepers.contains(WorkQueue.awayModelRetention) }
        world.clock.pass()
        try await eventually("the model is gone") { await world.gate.holder == nil && world.meter.isEmpty }
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        // It counts until nothing is left.
        #expect(await launch.queue.snapshot().allowsLowPower == false)
        #expect(world.state.results(.transcription, of: a).count == 1)
    }

    @Test func aRecordingFreesAModelThatWaitsForTheReturn() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(a)
        try await launch.runs(job)
        await launch.queue.setAppActive(false)
        await launch.transcription.set { $0.isHeld = false }
        try await launch.waits(job, .leftApp)
        #expect(!world.meter.isEmpty)
        await launch.queue.setRecording(true)
        try await eventually("the model is gone") { await world.gate.holder == nil && world.meter.isEmpty }
    }

    // MARK: Memory

    @Test func aWarningEndsTheLoadAfterAPieceAndNotBefore() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.holdsLoading = true }
        let job = await launch.transcribe(a)
        try await eventually("it loads") { world.meter.events == ["load transcription"] }
        await launch.queue.memoryWarning()
        await launch.transcription.set { $0.holdsLoading = false }
        try await launch.isDone()
        #expect(world.meter.events == [
            "load transcription", "transcription a 0", "close transcription",
            "load transcription", "transcription a 1", "transcription a 2", "close transcription",
        ])
        #expect(world.state.results(.transcription, of: a).map(\.job) == [job])
        // Nothing is loaded: it does nothing.
        await launch.queue.memoryWarning()
        await launch.transcribe(b)
        try await launch.isDone()
    }

    /// A kept model goes on with the next job, and the warning comes during any of the questions
    /// that the order asks the gate on the way.
    @Test(arguments: 0..<7) func aWarningWhileAKeptModelGoesOn(_ step: Int) async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(a)
        try await launch.runs(job)
        await launch.queue.setAppActive(false)
        await launch.transcription.set { $0.isHeld = false }
        try await launch.waits(job, .leftApp)

        var stop = try await GateStop(world.gate)
        let opening = Task { await launch.queue.setAppActive(true) }
        for _ in 0..<step {
            let next = try await GateStop(world.gate, after: stop)
            stop = next
        }
        try await Task.sleep(for: .milliseconds(2))
        // Its own message to the gate comes after the one that is on its way.
        let warning = Task(priority: .background) { await launch.queue.memoryWarning() }
        try await Task.sleep(for: .milliseconds(2))
        stop.end()
        _ = await (opening.value, warning.value)
        try await launch.isDone()
        #expect(world.meter.highest == 1)
    }

    @Test func aWarningFreesAModelThatIsOnlyKept() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(a)
        try await launch.runs(job)
        await launch.queue.setAppActive(false)
        await launch.transcription.set { $0.isHeld = false }
        try await launch.waits(job, .leftApp)
        await launch.queue.memoryWarning()
        try await eventually("the model is gone") { world.meter.isEmpty }
        // Whoever comes next would load into the memory that was just missing.
        try await eventually("the device rests") { world.rest.sleepers == [.seconds(10)] }
        #expect(await world.gate.holder != nil)
        world.rest.pass()
        try await eventually("the gate is free") { await world.gate.holder == nil }
        await launch.queue.setAppActive(true)
        try await launch.isDone()
    }

    /// The gate, and nobody else, waits. A recording needs no gate and is not held up by it.
    @Test func aRecordingBeginsDuringTheRest() async throws {
        let launch = await Launch(world)
        let job = try await rests(launch)
        await launch.queue.setRecording(true)
        #expect(await launch.state(job) == .waiting(.recording))
        #expect(world.rest.sleepers == [.seconds(10)])
        world.rest.pass()
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(world.meter.isEmpty)
        await launch.queue.setRecording(false)
        try await launch.isDone()
    }

    /// A model that never leaves the disk needs no rest, and a second warning no second one.
    @Test func onlyAModelInMemoryIsFollowedByARest() async throws {
        let launch = await Launch(world, active: false)
        let job = await launch.transcribe(a)
        try await launch.waits(job, .leftApp)
        await launch.queue.memoryWarning()
        #expect(await launch.state(job) == .waiting(.leftApp))
        await launch.queue.setAppActive(true)
        try await eventually("done without a rest") { await launch.job(job) == nil }

        let other = try await rests(launch)
        await launch.queue.memoryWarning()
        #expect(await launch.state(other) == .waiting(.lowMemory))
        world.rest.pass()
        try await eventually("done after one rest") { await launch.job(other) == nil }
        #expect(world.rest.sleepers.isEmpty)
    }

    /// Its model leaves memory only when the call ends, and that is when the rest begins.
    @Test func aCallThatComesBackAfterAWarningIsFollowedByARest() async throws {
        transcribed(b)
        let launch = await Launch(world)
        await launch.transcription.set { $0.hangs = true }
        let stuck = await launch.transcribe(a), other = await add(.summary, b, launch)
        try await eventually("it failed") { if case .failed? = await launch.state(stuck) { true } else { false } }
        await launch.queue.memoryWarning()
        #expect(world.rest.sleepers.isEmpty)
        await launch.transcription.endHang()
        try await eventually("the device rests") { world.rest.sleepers == [.seconds(10)] }
        #expect(await launch.state(other) == .waiting(.lowMemory))
        #expect(world.meter.isEmpty)
        world.rest.pass()
        try await eventually("the other is done") { await launch.job(other) == nil }
        #expect(world.meter.highest == 1)
    }

    /// A warning came in the first piece of this transcription, and its model is gone.
    private func rests(_ launch: Launch) async throws -> WorkJobID {
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(b)
        try await launch.runs(job)
        await launch.queue.memoryWarning()
        await launch.transcription.set { $0.isHeld = false }
        try await eventually("the device rests") { world.rest.sleepers == [.seconds(10)] }
        #expect(world.meter.isEmpty)
        return job
    }

    // MARK: Models

    @Test func aMissingModelHoldsNobodyUp() async throws {
        let launch = await Launch(world, active: false)
        transcribed(b)
        await launch.transcription.set { $0.answer = .missing(Installation.modelID) }
        let waiting = await launch.transcribe(a), other = await add(.summary, b, launch)
        await launch.queue.setAppActive(true)
        try await eventually("the other is done") { await launch.job(other) == nil }
        #expect(await launch.state(waiting) == .waiting(.needsModel(Installation.modelID)))
        await launch.transcription.become(.ready)
        try await launch.isDone()
        #expect(world.state.results(.transcription, of: a).count == 1)
    }

    @Test func aCallThatDoesNotComeBackKeepsTheGate() async throws {
        transcribed(b)
        let launch = await Launch(world)
        await launch.transcription.set { $0.hangs = true }
        let stuck = await launch.transcribe(a), other = await add(.summary, b, launch)
        try await eventually("it failed") { if case .failed? = await launch.state(stuck) { true } else { false } }
        #expect(await launch.state(other) == .waiting(.turn))
        #expect(await world.gate.holder == "transcription")
        #expect(world.meter.events.filter { $0.hasPrefix("load") }.count == 1)
        await launch.transcription.endHang()
        try await launch.isDone()
        #expect(world.meter.highest == 1)
        #expect(world.state.results(.summary, of: b).count == 1)
    }

    /// Somebody else has the gate, and meanwhile another job becomes the first one.
    @Test(arguments: [false, true]) func theFirstJobGetsTheGateAndNotTheOneThatWaitedLonger(byPause: Bool) async throws {
        transcribed(b)
        let lease = try await world.gate.acquire(owner: "other", for: WorkJobID())
        let launch = await Launch(world)
        let first = await launch.transcribe(a), second = await launch.transcribe(c), third = await add(.summary, b, launch)
        try await eventually("it stands in line") { await world.gate.waiterCount > 0 }
        try await eventually("it can go first") { await launch.job(third)?.canDoNext == true }
        if byPause {
            try await launch.queue.pause(first)
            try await launch.queue.pause(second)
        } else {
            try await launch.queue.doNext(third)
        }
        #expect(world.meter.events.isEmpty)
        await world.gate.release(lease)
        try await eventually("the third is done") { await launch.job(third) == nil }
        #expect(world.meter.events.first == "load summary")
        for job in [first, second] { try? await launch.queue.resume(job) }
        try await launch.isDone()
    }

    // MARK: Asking again, failures, deleted recordings

    @Test func askingAgainChangesNothing() async throws {
        transcribed(a)
        let launch = await Launch(world, active: false)
        let job = await launch.queue.add(.summary, for: a, WorkRequest(writer: "apple"), origin: .person)
        #expect(await launch.queue.add(.summary, for: a, WorkRequest(writer: "other"), origin: .person) == job)
        #expect(await launch.queue.snapshot().jobs.count == 1)
        let request = try #require(try world.json(job)["request"] as? [String: Any])
        #expect(request["writer"] as? String == "apple")
    }

    /// The automatic one could go without a word. What a person asked for waits and says why.
    @Test func askingForWhatComesUnaskedMakesItOnesOwn() async throws {
        let launch = await Launch(world, wantsSpeakers: true)
        await launch.speakers.set { $0.answer = .checking }
        await launch.transcribe(a)
        // The transcription leaves a moment after the speakers' job is written.
        try await eventually("only the speakers are left") { await launch.queue.snapshot().jobs.map(\.kind) == [.speakers] }
        let job = await launch.queue.add(.speakers, for: a, WorkRequest(speakers: 3), origin: .person)
        #expect(await order(launch) == [job])
        #expect((try world.json(job)["request"] as? [String: Any])?["speakers"] as? Int == 3)
        await launch.speakers.set { $0.isWanted = false }
        await launch.speakers.become(.missing(nil))
        try await launch.waits(job, .needsModel(nil))
        await launch.speakers.become(.ready)
        try await launch.isDone()
        #expect(world.state.results(.speakers, of: a).map(\.job) == [job])
    }

    @Test func aFullDiskRunsNothingAndSaysSo() async throws {
        transcribed(a)
        let launch = await Launch(world)
        world.isFull = true
        let job = await add(.summary, a, launch)
        guard case .failed(let why)? = await launch.state(job) else {
            Issue.record("It does not say so")
            return
        }
        #expect(why.message?.contains("storage") == true && why.remedy == .retry)
        await #expect(throws: WorkQueueError.notSaved) { try await launch.queue.retry(job) }
        #expect(await launch.summary.performed.isEmpty && world.files.isEmpty)
        // A second try is one row and not two.
        let again = await add(.summary, a, launch)
        #expect(await order(launch) == [again])
        // In memory only.
        #expect(await Launch(world).queue.snapshot().jobs.isEmpty)
        world.isFull = false
        try await launch.queue.retry(again)
        try await launch.isDone()
        #expect(world.state.results(.summary, of: a).count == 1)
    }

    @Test func aCommandThatCannotBeWrittenIsNotDone() async throws {
        let launch = await Launch(world, active: false)
        let first = await launch.transcribe(a), second = await launch.transcribe(b), third = await launch.transcribe(c)
        try await eventually("they are ready") { await launch.job(first)?.isNext == true }
        try await launch.queue.pause(third)
        world.isFull = true
        let before = await launch.queue.snapshot(), files = world.files
        await #expect(throws: WorkQueueError.notSaved) { try await launch.queue.pause(second) }
        await #expect(throws: WorkQueueError.notSaved) { try await launch.queue.doNext(third) }
        await #expect(throws: WorkQueueError.notSaved) { try await launch.queue.resume(third) }
        #expect(await launch.queue.snapshot() == before && world.files == files)
    }

    @Test func aNewerTranscriptionTakesThePlaceOfTheOneBefore() async throws {
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let old = await launch.transcribe(a)
        try await launch.runs(old)
        let new = await launch.transcribe(a)
        #expect(await order(launch) == [new])
        await launch.transcription.set { $0.isHeld = false }
        try await launch.isDone()
        #expect(world.state.results(.transcription, of: a).map(\.job) == [new])
        #expect(world.files.isEmpty)
    }

    enum FailureEnd: CaseIterable, Sendable { case tryAgain, dismiss, newTranscript, deleted }

    @Test(arguments: FailureEnd.allCases) func aFailedTranscriptionIsListedUntil(_ end: FailureEnd) async throws {
        let first = await Launch(world)
        await first.transcription.set { $0.failure = WorkFailure(code: "ENGINE_FAILED", message: "m", technical: "t", remedy: .retry) }
        let job = await first.transcribe(a)
        try await first.isDone()
        // Over a restart as well, below the work.
        let launch = await Launch(world, active: false)
        let other = await launch.transcribe(b)
        #expect(await order(launch) == [other, job])
        #expect(await launch.state(job) == .failed(WorkFailure(code: "ENGINE_FAILED", message: "m", technical: "t", remedy: .retry)))
        await #expect(throws: WorkQueueError.notThere) { try await launch.queue.pause(job) }
        await #expect(throws: WorkQueueError.notThere) { try await launch.queue.dismiss(other) }
        switch end {
        case .tryAgain: try await launch.queue.retry(job)
        case .dismiss: try await launch.queue.dismiss(job)
        case .newTranscript: _ = await launch.queue.transcriptWasSaved(for: a)
        case .deleted:
            world.change { $0.recordings.remove(a) }
            await launch.queue.recordingWasDeleted(a)
        }
        #expect(await launch.job(job) == nil)
        #expect(world.files["\(job.rawValue.uuidString).json"] == nil)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.results(.transcription, of: a).count == (end == .tryAgain ? 1 : 0))
    }

    @Test func aFailedSummaryCanBeTriedAgain() async throws {
        transcribed(a)
        let launch = await Launch(world), failure = WorkFailure(code: "X", remedy: .retry)
        let endings = await launch.queue.endings()
        await launch.summary.set { $0.failure = failure }
        let job = await add(.summary, a, launch)
        try await eventually("it failed") { await launch.state(job) == .failed(failure) }
        await launch.summary.set { $0.failure = nil }
        try await launch.queue.retry(job)
        try await launch.isDone()
        #expect(world.state.results(.summary, of: a).map(\.job) == [job])
        var news = endings.makeAsyncIterator()
        #expect(await [news.next()?.result, news.next()?.result] == [.failed(failure), .done])
    }

    @Test func aDeletedRecordingLeavesNothing() async throws {
        transcribed(a, b)
        let launch = await Launch(world)
        await launch.summary.set { $0.isHeld = true }
        let running = await add(.summary, a, launch)
        try await launch.runs(running)
        await launch.transcribe(a)
        _ = await add(.speakers, a, launch)
        let other = await add(.summary, b, launch)
        world.change { $0.recordings.remove(a) }
        await launch.queue.recordingWasDeleted(a)
        #expect(await order(launch) == [other])
        await launch.summary.set { $0.isHeld = false }
        try await launch.isDone()
        #expect(world.files.isEmpty && world.state.transcriptions.isEmpty && world.state.pieces.isEmpty)
        #expect(world.state.saved.filter { $0.recording == a }.count == 1)
    }

    /// Off the app while the recording was deleted: found at the next start.
    @Test func aRecordingDeletedBeforeAKill() async throws {
        transcribed(a)
        let launch = await Launch(world, active: false)
        _ = await add(.summary, a, launch)
        world.change { $0.recordings.remove(a) }
        #expect(await Launch(world).queue.snapshot().jobs.isEmpty)
        #expect(world.files.isEmpty)
    }

    @Test func theStreamBeginsWithWhatIsThere() async throws {
        let launch = await Launch(world, active: false)
        let job = await launch.transcribe(a)
        var stream = await launch.queue.snapshots().makeAsyncIterator()
        #expect(await stream.next()?.jobs.map(\.id) == [job])
        await launch.queue.setAppActive(true)
        while let next = await stream.next() { if next.jobs.isEmpty { break } }
        #expect(world.state.results(.transcription, of: a).count == 1)
    }
}

/// Knows how many listen.
private final class CountingCenter: NotificationCenter, @unchecked Sendable {
    private let count = Mutex(0)
    var listeners: Int { count.withLock { $0 } }

    override func addObserver(
        forName name: NSNotification.Name?, object: Any?, queue: OperationQueue?, using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        count.withLock { $0 += 1 }
        return super.addObserver(forName: name, object: object, queue: queue, using: block)
    }

    override func removeObserver(_ observer: Any) {
        count.withLock { $0 -= 1 }
        super.removeObserver(observer)
    }
}

/// Holds up the gate itself, so that whoever asks it something waits for the answer.
private struct GateStop {
    private let begun = DispatchSemaphore(value: 0), over = DispatchSemaphore(value: 0)

    /// - Parameter after: Ends, and whoever asked the gate before now gets the answer first.
    init(_ gate: HeavyWorkGate, after previous: GateStop? = nil) async throws {
        // Whoever is about to ask does so now.
        try await Task.sleep(for: .milliseconds(2))
        // The lowest priority of all who ask, or it would go before them.
        Task(priority: .utility) { [begun, over] in await gate.stand(begun, over) }
        if let previous {
            try await Task.sleep(for: .milliseconds(1))
            previous.end()
        }
        try await eventually("the gate stands") { stands }
    }

    private var stands: Bool { begun.wait(timeout: .now()) == .success }
    func end() { over.signal() }
}

private extension HeavyWorkGate {
    func stand(_ begun: DispatchSemaphore, _ over: DispatchSemaphore) {
        begun.signal()
        over.wait()
    }
}

private extension WorkQueue {
    /// In one step of the actor, so that nothing else the queue does is counted.
    func timesSortedForASnapshot() -> Int {
        let before = timesSorted
        _ = snapshot()
        return timesSorted - before
    }
}
