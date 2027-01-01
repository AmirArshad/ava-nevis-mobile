import AVCore
import Foundation
import Synchronization
import Testing
@testable import AVWork

/// Stands for the system: begins a task when the test says so, and ends it.
final class FakeScheduler: RunScheduler {
    final class Run: RunTask {
        struct State {
            var activities: [RunActivity] = []
            var reports: [(completed: Int, total: Int)] = []
            var completions: [Bool] = []
            /// How many models were in memory when it was completed.
            var modelsAtEnd = 0
            var isGranted = false, isWithdrawn = false
        }
        let id: UUID, needsGraphics: Bool
        let state = Mutex(State())
        private let granted: @Sendable (any RunTask) -> Void
        private let expired: @Sendable () -> Void
        private let meter: ModelMeter

        init(
            _ id: UUID, _ activity: RunActivity, _ needsGraphics: Bool, _ meter: ModelMeter,
            granted: @escaping @Sendable (any RunTask) -> Void, expired: @escaping @Sendable () -> Void
        ) {
            (self.id, self.needsGraphics, self.meter, self.granted, self.expired) = (id, needsGraphics, meter, granted, expired)
            state.withLock { $0.activities = [activity] }
        }

        func grant() {
            state.withLock { $0.isGranted = true }
            granted(self)
        }
        func expire() { expired() }
        func report(_ completed: Int, of total: Int) { state.withLock { $0.reports.append((completed, total)) } }
        func show(_ activity: RunActivity) { state.withLock { $0.activities.append(activity) } }
        func complete(success: Bool) {
            state.withLock {
                $0.completions.append(success)
                $0.modelsAtEnd = meter.isEmpty ? 0 : 1
            }
        }

        var completions: [Bool] { state.withLock { $0.completions } }
        var isWithdrawn: Bool { state.withLock { $0.isWithdrawn } }
        var isGranted: Bool { state.withLock { $0.isGranted } }
        var last: (completed: Int, total: Int)? { state.withLock { $0.reports.last } }
    }

    struct State {
        var runs: [Run] = []
        var offersGraphics = false, refuses = false
        /// Otherwise the test grants.
        var grantsAtOnce = true
        var beforeAnswer: (@Sendable () async -> Void)?
    }
    let state = Mutex(State())
    private let meter: ModelMeter
    init(_ meter: ModelMeter) { self.meter = meter }

    var runs: [Run] { state.withLock { $0.runs } }
    var offersGraphics: Bool { state.withLock { $0.offersGraphics } }

    func submit(
        _ run: UUID, _ activity: RunActivity, needsGraphics: Bool,
        granted: @escaping @Sendable (any RunTask) -> Void, expired: @escaping @Sendable () -> Void
    ) async -> Bool {
        await state.withLock { $0.beforeAnswer }?()
        let new = Run(run, activity, needsGraphics, meter, granted: granted, expired: expired)
        let grants: Bool? = state.withLock {
            guard !$0.refuses else { return nil }
            $0.runs.append(new)
            return $0.grantsAtOnce
        }
        if grants == true { new.grant() }
        return grants != nil
    }

    func withdraw(_ run: UUID) { runs.first { $0.id == run }?.state.withLock { $0.isWithdrawn = true } }
}

extension OffScreenRules {
    /// As if an iPhone had shown everything.
    static let allProved = OffScreenRules(table: table.map { row in
        var row = row
        row.provedOn = [26, 27]
        return row
    }, system: 26, hasInferenceEntitlement: false)
}

/// Work after the app is left, with a system that does what a test says.
@Suite(.timeLimit(.minutes(3))) struct LeavingTests {
    private let world: Installation
    private let system: FakeScheduler
    private let a = RecordingID("a"), b = RecordingID("b"), c = RecordingID("c")

    init() throws {
        world = try Installation()
        world.add(a, b, c)
        system = FakeScheduler(world.meter)
    }

    private func launch(_ rules: OffScreenRules = .allProved, starts: Bool = true, wantsSpeakers: Bool = false) async -> Launch {
        await Launch(world, starts: starts, wantsSpeakers: wantsSpeakers, scheduler: system, rules: rules)
    }

    private func transcribed(_ ids: RecordingID...) {
        for id in ids { world.change { $0.saved.append(.init(kind: .transcription, recording: id, job: WorkJobID())) } }
    }

    private func ask(_ kind: WorkKind, _ id: RecordingID, _ launch: Launch) async -> WorkJobID {
        if kind == .transcription { return await launch.transcribeAsked(id) }
        return await launch.queue.add(kind, for: id, WorkRequest(), origin: .person)
    }

    private func hold(_ launch: Launch, _ isHeld: Bool) async { for performer in launch.performers { await performer.set { $0.isHeld = isHeld } } }

    /// The run once the queue has heard of the grant.
    private func granted(_ launch: Launch, _ id: WorkJobID, _ number: Int = 0) async throws -> FakeScheduler.Run {
        try await eventually("it is granted") { await launch.job(id)?.runsAfterLeaving == true && system.runs.count > number }
        return system.runs[number]
    }

    private func completed(_ run: FakeScheduler.Run) async throws { try await eventually("the task is completed") { !run.completions.isEmpty } }

    /// A held job of each kind, in a granted run, and the app is left.
    private func away(_ launch: Launch, _ kind: WorkKind) async throws -> (job: WorkJobID, run: FakeScheduler.Run) {
        if kind != .transcription { transcribed(a) }
        await hold(launch, true)
        let job = await ask(kind, a, launch)
        try await launch.runs(job)
        let run = try await granted(launch, job)
        await launch.queue.setAppActive(false)
        return (job, run)
    }

    // MARK: What is proved

    /// An iPhone with iOS 27 has shown it for six engines, and for nothing else.
    @Test func whatIsProved() {
        #expect(OffScreenRules.table.map(\.engine) == WorkEngine.allCases)
        let shown: Set<WorkEngine> = [.parakeet, .tinyASR, .appleSpeech, .communityOne, .nemotron, .appleSummary]
        for number in 26...28 {
            let rules = OffScreenRules(table: OffScreenRules.table, system: number, hasInferenceEntitlement: true)
            for engine in WorkEngine.allCases {
                #expect(rules.answer(for: engine, offersGraphics: true) == (number == 27 && shown.contains(engine) ? .runs(needsGraphics: false) : .pauses))
            }
            #expect(rules.allowsAny == (number == 27))
        }
    }

    @Test func whatIsNotProvedChangesNothing() async throws {
        let launch = await launch(OffScreenRules(table: OffScreenRules.table, system: 26, hasInferenceEntitlement: true))
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        try await launch.runs(job)
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(system.runs.isEmpty)
    }

    @Test func theTableAndTheEntitlement() {
        func answer(_ engine: WorkEngine, _ system: Int, _ isEntitled: Bool, _ graphics: Bool = false) -> OffScreenRules.Answer {
            OffScreenRules(table: OffScreenRules.allProved.table, system: system, hasInferenceEntitlement: isEntitled).answer(for: engine, offersGraphics: graphics)
        }
        for engine in [WorkEngine.parakeet, .communityOne, .nemotron, .appleSpeech, .appleSummary] {
            #expect(answer(engine, 26, false) == .runs(needsGraphics: false))
            #expect(answer(engine, 27, false) == .pauses)
            #expect(answer(engine, 27, true) == .runs(needsGraphics: false))
            #expect(answer(engine, 28, true) == .pauses)
        }
        #expect(answer(.tinyASR, 27, false) == .runs(needsGraphics: false))
        for engine in [WorkEngine.bonsai, .gemma] {
            #expect(answer(engine, 27, true) == .pauses)
            #expect(answer(engine, 26, false, true) == .runs(needsGraphics: true))
        }
    }

    // MARK: A run

    @Test func aRunGoesOnToItsEnd() async throws {
        let launch = await launch()
        await hold(launch, true)
        let first = await ask(.transcription, a, launch), second = await ask(.transcription, b, launch), summary = await ask(.summary, a, launch)
        try await launch.runs(first)
        for id in [second, summary] { _ = try await granted(launch, id) }
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await eventually("all is done") { await launch.queue.snapshot().jobs.isEmpty }
        #expect(system.runs.count == 1)
        let run = system.runs[0]
        try await completed(run)
        #expect(run.completions == [true] && run.state.withLock { $0.modelsAtEnd } == 0)
        #expect(world.meter.highest == 1)
        // Progress never goes back, and the end is the whole.
        let reports = run.state.withLock { $0.reports }
        #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.completed <= $1.completed && $0.total <= $1.total })
        #expect(reports.last?.completed == 300 && reports.last?.total == 300)
        let shown = run.state.withLock { $0.activities }
        #expect(shown.contains(RunActivity(kind: .transcription, stage: .working, number: 1, count: 3)))
        #expect(shown.contains(RunActivity(kind: .summary, stage: .working, number: 2, count: 3)) || shown.contains(RunActivity(kind: .summary, stage: .working, number: 3, count: 3)))
    }

    // MARK: The switch in Settings

    /// Off before anything is asked for: the system hears nothing, and the work goes on at the return.
    @Test(arguments: WorkKind.allCases) func switchedOffEverythingPausesOnLeaving(_ kind: WorkKind) async throws {
        let launch = await launch()
        await launch.queue.setMayWorkAway(false)
        if kind != .transcription { transcribed(a) }
        await hold(launch, true)
        let job = await ask(kind, a, launch)
        try await launch.runs(job)
        for _ in 0..<50 { await Task.yield() }
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.saved.contains { $0.job == job } && system.runs.isEmpty)
    }

    /// While one job runs and another waits. Both go on on screen, the system's activity goes at once, and
    /// nothing is lost. Switched on again, both may go on after leaving.
    @Test func switchedWhileWorkRunsAndWaits() async throws {
        let launch = await launch()
        await hold(launch, true)
        let first = await ask(.transcription, a, launch), second = await ask(.transcription, b, launch)
        let paused = await ask(.transcription, c, launch)
        try await launch.queue.pause(paused)
        try await launch.runs(first)
        _ = try await granted(launch, first)
        try await eventually("both may go on") { await launch.job(second)?.runsAfterLeaving == true }
        let performed = await launch.transcription.performed.count

        await launch.queue.setMayWorkAway(false)
        try await completed(system.runs[0])
        for id in [first, second] { #expect(await launch.job(id)?.runsAfterLeaving == false) }
        #expect(await launch.state(first) == .running(fraction: 0))

        await launch.queue.setMayWorkAway(true)
        _ = try await granted(launch, first, 1)
        try await eventually("both may go on again") { await launch.job(second)?.runsAfterLeaving == true }
        #expect(await launch.job(paused)?.runsAfterLeaving == false)
        #expect(await launch.transcription.performed.count == performed)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await completed(system.runs[1])
        #expect(system.runs.count == 2 && system.runs[1].completions == [true])
        #expect(Set(world.state.saved.map(\.job)) == [first, second])
        #expect(await launch.state(paused) == .waiting(.paused))
    }

    /// The word can arrive after the app was left.
    @Test func switchedOffJustAfterLeaving() async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, .transcription)
        await launch.queue.setMayWorkAway(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
        try await completed(run)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.saved.contains { $0.job == job })
    }

    /// The system's leave comes after the switch was moved.
    @Test func aLateGrantAfterSwitchingOffStartsNothing() async throws {
        system.state.withLock { $0.grantsAtOnce = false }
        let launch = await launch()
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        try await launch.runs(job)
        try await eventually("it is asked for") { system.runs.count == 1 }
        await launch.queue.setMayWorkAway(false)
        system.runs[0].grant()
        for _ in 0..<50 { await Task.yield() }
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
        #expect(system.runs.count == 1)
    }

    /// Accepted is not granted.
    @Test func withoutTheGrantNothingRunsOffScreen() async throws {
        system.state.withLock { $0.grantsAtOnce = false }
        let launch = await launch()
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        try await launch.runs(job)
        try await eventually("it is asked for") { system.runs.count == 1 }
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
        // It comes after all, and the run is still wanted.
        system.runs[0].grant()
        try await eventually("it is done") { await launch.job(job) == nil }
        try await completed(system.runs[0])
        #expect(system.runs[0].completions == [true])
    }

    @Test func aRefusalIsKnownAtOnce() async throws {
        system.state.withLock { $0.refuses = true }
        let launch = await launch()
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        try await launch.runs(job)
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
        // The next thing that a person does asks again.
        system.state.withLock { $0.refuses = false }
        await hold(launch, true)
        await launch.queue.setAppActive(true)
        let other = await ask(.transcription, b, launch)
        _ = try await granted(launch, other)
        #expect(await launch.job(job)?.runsAfterLeaving == false)
    }

    @Test func aGrantAfterTheEndStartsNothing() async throws {
        system.state.withLock { $0.grantsAtOnce = false }
        let launch = await launch()
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        try await eventually("it is asked for") { system.runs.count == 1 }
        await launch.queue.setRecording(true)
        #expect(system.runs[0].isWithdrawn)
        system.runs[0].grant()
        try await completed(system.runs[0])
        #expect(system.runs[0].completions == [false])
        #expect(await launch.job(job)?.runsAfterLeaving == false)
    }

    /// The end can be told before the word that the task has begun.
    @Test func anEndThatOvertakesTheGrant() async throws {
        system.state.withLock { $0.grantsAtOnce = false }
        let launch = await launch()
        await hold(launch, true)
        _ = await ask(.transcription, a, launch)
        try await eventually("it is asked for") { system.runs.count == 1 }
        system.runs[0].expire()
        try await eventually("it is over") { system.runs[0].isWithdrawn }
        system.runs[0].grant()
        try await completed(system.runs[0])
        #expect(system.runs[0].completions == [false])
    }

    // MARK: Who belongs to it

    enum Act: CaseIterable { case resume, doNext, retry, ask, transcriptionAskedAgain }

    /// What was asked for before a restart waits until the person does something about it.
    @Test(arguments: Act.allCases) func aRestoredJobStaysOutUntilThePersonActs(_ act: Act) async throws {
        transcribed(a, b, c)
        let before = await Launch(world, active: false)
        let first = await before.queue.add(.summary, for: b, WorkRequest(), origin: .person)
        let kind: WorkKind = act == .transcriptionAskedAgain ? .transcription : .summary
        let restored = act == .transcriptionAskedAgain ? await before.transcribe(a) : await before.queue.add(.summary, for: a, WorkRequest(), origin: .person)
        if act == .resume { try await before.queue.pause(restored) }
        if act == .retry {
            await before.summary.set { $0.failure = WorkFailure(code: "x", remedy: .retry) }
            try await before.queue.doNext(restored)
            await before.queue.setAppActive(true)
            try await eventually("both failed") { await before.queue.snapshot().jobs.allSatisfy { if case .failed = $0.state { true } else { false } } }
        }

        let launch = await Launch(world, active: false, scheduler: system, rules: .allProved)
        await hold(launch, true)
        await launch.queue.setAppActive(true)
        if act != .retry { try await launch.runs(first) }
        #expect(system.runs.isEmpty)
        switch act {
        case .resume: try await launch.queue.resume(restored)
        case .doNext: try await launch.queue.doNext(restored)
        case .retry: try await launch.queue.retry(restored)
        case .ask: _ = await launch.queue.add(kind, for: a, WorkRequest(), origin: .person)
        case .transcriptionAskedAgain: await launch.queue.wasAskedFor(restored)
        }
        let run = try await granted(launch, restored)
        #expect(await launch.job(first)?.runsAfterLeaving != true)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await eventually("it is done") { await launch.job(restored) == nil }
        try await completed(run)
        #expect(run.completions == [true])
        if act != .retry { #expect(await launch.state(first) == .waiting(.leftApp)) }
    }

    @Test(arguments: [true, false]) func speakersFollowTheirTranscription(isOfTheRun: Bool) async throws {
        let launch = await launch(wantsSpeakers: true)
        await hold(launch, true)
        // Found again by the app itself, or asked for.
        if !isOfTheRun { await launch.transcribe(a) }
        let asked = await ask(.transcription, isOfTheRun ? a : b, launch)
        let run = try await granted(launch, asked)
        if !isOfTheRun {
            await launch.transcription.set { $0.isHeld = false }
            try await eventually("speakers of the other run") { if case .running? = await launch.queue.snapshot().jobs.first(where: { $0.kind == .speakers })?.state { true } else { await launch.job(asked) == nil } }
        }
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [true])
        #expect(world.state.results(.speakers, of: isOfTheRun ? a : b).count == 1)
        if isOfTheRun { #expect(run.last?.total == 200) } else {
            #expect(world.state.results(.speakers, of: a).isEmpty)
            #expect(await launch.queue.snapshot().jobs.map(\.state) == [.waiting(.leftApp)])
        }
    }

    /// They are known only after the end of the run that they follow from.
    @Test(arguments: [true, false]) func speakersGoWithTheRunTheyCameFrom(hasOtherRun: Bool) async throws {
        let launch = await launch(wantsSpeakers: true)
        await launch.speakers.set { ($0.holdsAnswer, $0.isHeld) = (true, true) }
        _ = await ask(.transcription, a, launch)
        try await eventually("speakers follow") { await launch.queue.snapshot().jobs.map(\.kind) == [.speakers] }
        try await eventually("it is granted") { system.runs.first?.isGranted == true }
        let speakers = try #require(await launch.queue.job(.speakers, for: a))
        system.runs[0].expire()
        try await completed(system.runs[0])
        if hasOtherRun {
            await launch.transcription.set { $0.isHeld = true }
            _ = try await granted(launch, await ask(.transcription, b, launch), 1)
        }
        await launch.speakers.set { $0.holdsAnswer = false }
        try await eventually("the answer is there") { await launch.state(speakers) != .waiting(.checkingModel) }
        if !hasOtherRun { try await launch.runs(speakers) }
        for _ in 0..<50 { await Task.yield() }
        #expect(system.runs.count == (hasOtherRun ? 2 : 1))
        #expect(await launch.job(speakers)?.runsAfterLeaving == false)
    }

    enum Outside: CaseIterable { case transcription, speakers }

    /// What it waits for is not in the run, so off screen it would never come to its turn.
    @Test(arguments: Outside.allCases) func nothingIsPromisedThatWaitsForWorkOutsideTheRun(_ outside: Outside) async throws {
        let launch = await launch(wantsSpeakers: outside == .speakers)
        await hold(launch, true)
        let transcription: WorkJobID
        if outside == .transcription { transcription = await launch.transcribe(a) } else {
            await launch.queue.add(.speakers, for: a, WorkRequest(), origin: .automatic)
            transcription = await ask(.transcription, a, launch)
        }
        let summary = await ask(.summary, a, launch)
        try await launch.runs(transcription)
        try await eventually("the summary belongs to it") { system.runs.first?.last?.total == (outside == .speakers ? 200 : 100) }
        #expect(await launch.job(transcription)?.runsAfterLeaving == (outside == .speakers))
        #expect(await launch.job(summary)?.runsAfterLeaving == false)
        // Nothing is in its way any more.
        await launch.transcription.set { $0.isHeld = false }
        await launch.speakers.set { $0.isHeld = false }
        try await eventually("it may go on") { await launch.job(summary)?.runsAfterLeaving == true }
    }

    /// The speakers come by themselves once there is a transcript, and the summary waits for them.
    @Test func nothingIsPromisedThatWillWaitForSpeakers() async throws {
        let rules = OffScreenRules(table: OffScreenRules.allProved.table.filter { $0.engine != .communityOne }, system: 26, hasInferenceEntitlement: false)
        let launch = await launch(rules, wantsSpeakers: true)
        await hold(launch, true)
        let transcription = await ask(.transcription, a, launch), summary = await ask(.summary, a, launch)
        _ = try await granted(launch, transcription)
        try await eventually("both belong to it") { system.runs[0].last?.total == 200 }
        #expect(await launch.job(summary)?.runsAfterLeaving == false)
        // Nobody wants them any more.
        await launch.speakers.set { $0.isWanted = false }
        await launch.queue.readinessChanged(.speakers)
        try await eventually("it may go on") { await launch.job(summary)?.runsAfterLeaving == true }
    }

    /// The person acted off screen, or the system must not be asked.
    @Test func whatIsAskedForOffScreenBeginsNoRun() async throws {
        let launch = await launch()
        await launch.queue.setAppActive(false)
        let job = await ask(.transcription, a, launch)
        try await launch.waits(job, .leftApp)
        await hold(launch, true)
        await launch.queue.setAppActive(true)
        try await launch.runs(job)
        #expect(system.runs.isEmpty)
    }

    @Test func aStopOfARecordingBeginsARunOnceItIsSaved() async throws {
        let launch = await launch()
        await hold(launch, true)
        await launch.queue.setRecording(true)
        let job = await ask(.transcription, a, launch)
        try await launch.waits(job, .recording)
        #expect(system.runs.isEmpty)
        await launch.queue.setRecording(false)
        _ = try await granted(launch, job)
    }

    /// The task has no graphics chip, and a job comes that needs it.
    @Test(arguments: [true, false]) func aJobForTheGraphicsChip(isOffered: Bool) async throws {
        transcribed(b)
        system.state.withLock { $0.offersGraphics = isOffered }
        let launch = await launch()
        await launch.summary.set { $0.uses = .bonsai }
        await hold(launch, true)
        let first = await ask(.transcription, a, launch)
        let run = try await granted(launch, first)
        let summary = await ask(.summary, b, launch)
        if isOffered {
            _ = try await granted(launch, summary, 1)
            #expect(run.completions == [false] && !run.needsGraphics && system.runs[1].needsGraphics)
            #expect(await launch.job(first)?.runsAfterLeaving == true)
        } else {
            try await eventually("it is ready") { await launch.job(summary)?.state == .waiting(.turn) }
            #expect(await launch.job(summary)?.runsAfterLeaving == false && system.runs.count == 1)
        }
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await completed(system.runs.last!)
        #expect(system.runs.last?.completions == [true])
        #expect(world.state.results(.summary, of: b).count == (isOffered ? 1 : 0))
    }

    /// Another engine than the one that was asked about comes to work.
    @Test func anEngineThatMayNotWorkOffScreenDoesNot() async throws {
        transcribed(a)
        let launch = await launch(OffScreenRules(table: [.init(engine: .communityOne, chip: .neuralEngine, provedOn: [26])], system: 26, hasInferenceEntitlement: false))
        let job = await ask(.speakers, a, launch)
        await launch.speakers.set { $0.loads = .nemotron; $0.isHeld = true }
        try await eventually("it was asked for") { !system.runs.isEmpty || world.state.results(.speakers, of: a).count == 1 }
        await launch.queue.setAppActive(false)
        try await eventually("it does not go on") { let state = await launch.state(job); return state == nil || state == .waiting(.leftApp) }
    }

    // MARK: The end

    @Test(arguments: WorkKind.allCases) func theEndByTheSystemIsAPause(_ kind: WorkKind) async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, kind)
        // It went on.
        for _ in 0..<50 { await Task.yield() }
        #expect(await launch.performers[kind.rawValue].interruptions.isEmpty)
        run.expire()
        try await eventually("it is told") { await launch.job(job)?.runsAfterLeaving == false }
        await hold(launch, false)
        try await launch.waits(job, .endedBySystem)
        try await completed(run)
        #expect(run.completions == [false] && run.state.withLock { $0.modelsAtEnd } == 0)
        #expect(await launch.performers[kind.rawValue].interruptions == (kind == .transcription ? [] : [.leftApp]))
        // It is not lost, and goes on at the return. Nothing is asked of the system for that.
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.saved.contains { $0.job == job } && system.runs.count == 1)
    }

    @Test(arguments: WorkKind.allCases) func theEndDuringALoad(_ kind: WorkKind) async throws {
        if kind != .transcription { transcribed(a) }
        let launch = await launch()
        await launch.performers[kind.rawValue].set { $0.holdsLoading = true }
        let job = await ask(kind, a, launch)
        let run = try await granted(launch, job)
        try await eventually("it loads") { !world.meter.isEmpty }
        await launch.queue.setAppActive(false)
        run.expire()
        try await eventually("it is told") { await launch.job(job)?.runsAfterLeaving == false }
        // The load of a transcription cannot be stopped. The task does not wait for it for ever.
        if kind == .transcription {
            try await eventually("the time runs") { world.clock.sleepers.contains(WorkQueue.closingTime) }
            #expect(run.completions.isEmpty)
            world.clock.pass()
        }
        try await completed(run)
        await launch.performers[kind.rawValue].set { $0.holdsLoading = false }
        try await launch.waits(job, .endedBySystem)
        #expect(run.completions == [false])
        #expect(!world.meter.events.contains { $0.hasPrefix("\(kind) ") })
    }

    /// On screen the work goes on, for it needs no task there.
    @Test func theEndOnScreenStopsNothing() async throws {
        let launch = await launch()
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        let run = try await granted(launch, job)
        try await launch.runs(job)
        run.expire()
        try await completed(run)
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        #expect(await launch.state(job) == .running(fraction: 0))
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await launch.waits(job, .leftApp)
    }

    @Test func threeEndsAtOnceAreOne() async throws {
        for _ in 0..<20 {
            let world = try Installation()
            world.add(a)
            let system = FakeScheduler(world.meter)
            let launch = await Launch(world, scheduler: system, rules: .allProved)
            await launch.transcription.set { $0.isHeld = true }
            let job = await launch.transcribeAsked(a)
            try await eventually("it is granted") { await launch.job(job)?.runsAfterLeaving == true }
            await launch.queue.setAppActive(false)
            let run = system.runs[0]
            await withTaskGroup(of: Void.self) { group in
                group.addTask { run.expire() }
                group.addTask { await launch.queue.setRecording(true) }
                group.addTask { await launch.transcription.set { $0.isHeld = false } }
            }
            try await eventually("the task is completed") { !run.completions.isEmpty }
            world.clock.pass()
            for _ in 0..<50 { await Task.yield() }
            #expect(run.completions.count == 1)
        }
    }

    @Test func aModelThatDoesNotCloseHoldsTheTaskForFiveSeconds() async throws {
        let launch = await launch()
        await launch.speakers.set { $0.isDeaf = true }
        let (_, run) = try await away(launch, .speakers)
        run.expire()
        try await eventually("the time runs") { world.clock.sleepers.contains(.seconds(5)) }
        #expect(run.completions.isEmpty)
        world.clock.pass()
        try await completed(run)
        #expect(run.completions == [false])
        // The device stays taken until the model is gone.
        #expect(await world.gate.holder != nil)
        await hold(launch, false)
        try await eventually("the gate is free") { await world.gate.holder == nil }
        #expect(run.completions == [false])
    }

    /// The model that has to go is the one from off screen, wherever the app is by now.
    @Test(arguments: [true, false]) func comingBackDoesNotCutTheClosingShort(itCloses: Bool) async throws {
        let launch = await launch()
        await launch.speakers.set { $0.isDeaf = true }
        let (_, run) = try await away(launch, .speakers)
        run.expire()
        try await eventually("the time runs") { world.clock.sleepers.contains(WorkQueue.closingTime) }
        await launch.queue.setAppActive(true)
        for _ in 0..<50 { await Task.yield() }
        #expect(run.completions.isEmpty)
        if itCloses { await hold(launch, false) } else { world.clock.pass() }
        try await completed(run)
        #expect(run.completions == [false])
    }

    /// What has to stop on screen has a model to close too.
    @Test(arguments: [true, false], [true, false]) func aStopOnScreenWaitsForTheModel(byHeat: Bool, itCloses: Bool) async throws {
        transcribed(a)
        let launch = await launch()
        await launch.speakers.set { ($0.isDeaf, $0.isHeld) = (true, true) }
        let job = await ask(.speakers, a, launch)
        let run = try await granted(launch, job)
        try await launch.runs(job)
        if byHeat {
            world.isHot = true
            try await eventually("heat is looked at") { world.clock.sleepers.contains(WorkQueue.coolingPause) }
            world.clock.pass()
        } else { await launch.queue.setRecording(true) }
        try await eventually("the time runs") { world.clock.sleepers.contains(WorkQueue.closingTime) }
        // Over before the model is gone: that changes nothing about it.
        world.isHot = false
        await launch.queue.setRecording(false)
        for _ in 0..<50 { await Task.yield() }
        #expect(run.completions.isEmpty)
        if itCloses { await hold(launch, false) } else { world.clock.pass() }
        try await completed(run)
        #expect(run.completions == [false])
    }

    @Test func aRunWithOneFailureIsNoSuccess() async throws {
        transcribed(a)
        let launch = await launch()
        await hold(launch, true)
        let good = await ask(.transcription, b, launch), bad = await ask(.summary, a, launch)
        _ = try await granted(launch, good)
        let run = try await granted(launch, bad)
        await launch.summary.set { $0.failure = WorkFailure(code: "x", remedy: .retry) }
        // On screen it is a failure like any other.
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [false])
        #expect(world.state.saved.contains { $0.job == good })
    }

    /// Off screen the system may refuse an engine all the same.
    @Test func aFailureOffScreenIsAPause() async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, .summary)
        await launch.summary.set { $0.failure = WorkFailure(code: "x", remedy: .retry) }
        await hold(launch, false)
        try await launch.waits(job, .endedBySystem)
        try await completed(run)
        await launch.summary.set { $0.failure = nil }
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.saved.contains { $0.job == job })
    }

    /// The error belongs to the time off screen, also when the app is opened before it arrives.
    /// On screen the same error counts.
    @Test(arguments: [true, false]) func aFailureThatArrivesAfterTheReturnIsNone(itComesAgain: Bool) async throws {
        let launch = await launch()
        let (job, _) = try await away(launch, .summary)
        let performed = await launch.summary.performed.count
        await launch.queue.setAppActive(true)
        #expect(await launch.queue.isFailureOfLeaving(job))
        await launch.summary.set { $0.failure = WorkFailure(code: "x", remedy: .retry) }
        if itComesAgain {
            await hold(launch, false)
            try await eventually("it fails") { await launch.state(job) == .failed(WorkFailure(code: "x", remedy: .retry)) }
            #expect(await launch.summary.performed.count == performed + 1)
        } else {
            await launch.summary.set { $0.failure = nil }
            await hold(launch, false)
            try await launch.isDone()
            #expect(world.state.saved.contains { $0.job == job })
        }
    }

    /// Left again before a piece was saved on screen: the same one would only fail off screen again.
    @Test func aLateFailureKeepsItFromTheNextLeavingToo() async throws {
        let launch = await launch()
        let (job, _) = try await away(launch, .summary)
        await launch.queue.setAppActive(true)
        #expect(await launch.job(job)?.runsAfterLeaving == true)
        #expect(await launch.queue.isFailureOfLeaving(job))
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        await launch.queue.savedPiece(of: job, fraction: 0.5)
        #expect(await launch.job(job)?.runsAfterLeaving == true, "it works on screen")
    }

    /// It is tried on screen next. Off screen it could be taken away again and again.
    @Test func whatFailedOffScreenIsNotTriedThereAgain() async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, .speakers)
        await launch.speakers.set { $0.failure = WorkFailure(code: "x", remedy: .retry) }
        await hold(launch, false)
        try await launch.waits(job, .endedBySystem)
        try await completed(run)
        await launch.speakers.set { ($0.failure, $0.isHeld) = (nil, true) }
        await launch.queue.setAppActive(true)
        try await launch.runs(job)
        try await launch.queue.doNext(job)
        for _ in 0..<50 { await Task.yield() }
        #expect(await launch.job(job)?.runsAfterLeaving == false && system.runs.count == 1)
        await launch.queue.setAppActive(false)
        try await launch.waits(job, .leftApp)
        await hold(launch, false)
        await launch.queue.setAppActive(true)
        try await launch.isDone()
        #expect(world.state.saved.contains { $0.job == job })
    }

    /// Nobody takes the processor away.
    @Test func anEngineOnTheProcessorFailsAlsoOffScreen() async throws {
        let launch = await launch()
        await launch.transcription.set { $0.uses = .tinyASR }
        let (job, run) = try await away(launch, .transcription)
        await launch.transcription.set { $0.failure = WorkFailure(code: "x", remedy: .retry) }
        await hold(launch, false)
        try await completed(run)
        #expect(await launch.state(job) == .failed(WorkFailure(code: "x", remedy: .retry)))
    }

    @Test(arguments: WorkKind.allCases) func aRecordingEndsTheRun(_ kind: WorkKind) async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, kind)
        await launch.queue.setRecording(true)
        #expect(await launch.job(job)?.runsAfterLeaving == false)
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [false])
        // After it nothing goes on before the app is opened.
        await launch.queue.setRecording(false)
        try await launch.waits(job, .leftApp)
        for _ in 0..<50 { await Task.yield() }
        #expect(world.meter.isEmpty && system.runs.count == 1)
    }

    enum Condition: CaseIterable { case lowPower, heat }

    @Test(arguments: Condition.allCases, WorkKind.allCases) func lowPowerAndHeatEndTheRun(_ condition: Condition, _ kind: WorkKind) async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, kind)
        let wait: WorkWait = condition == .heat ? .tooHot : .lowPower
        if condition == .heat {
            world.isHot = true
            try await eventually("heat is looked at") { world.clock.sleepers.contains(WorkQueue.coolingPause) }
            world.clock.pass()
        } else { await launch.queue.setLowPower(true) }
        try await eventually("it is told") { await launch.job(job)?.runsAfterLeaving == false }
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [false])
        try await launch.waits(job, wait)
        // The reason stays until the app is opened, also when it is over.
        world.isHot = false
        world.clock.pass()
        await launch.queue.setLowPower(false)
        for _ in 0..<50 { await Task.yield() }
        #expect(await launch.state(job) == .waiting(wait))
        await launch.queue.setAppActive(true)
        try await launch.isDone()
    }

    /// The system would end a task that is silent while the iPhone cools down.
    @Test func heatEndsTheRunOnScreenToo() async throws {
        let launch = await launch()
        await hold(launch, true)
        let job = await ask(.transcription, a, launch)
        let run = try await granted(launch, job)
        try await launch.runs(job)
        world.isHot = true
        try await eventually("heat is looked at") { world.clock.sleepers.contains(WorkQueue.coolingPause) }
        world.clock.pass()
        try await eventually("it is told") { await launch.job(job)?.runsAfterLeaving == false }
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [false])
        try await launch.waits(job, .tooHot)
        world.isHot = false
        try await launch.isDone()
        #expect(system.runs.count == 1 && world.state.saved.contains { $0.job == job })
    }

    @Test(arguments: [true, false]) func continueAnyway(isBeforeLeaving: Bool) async throws {
        let launch = await launch()
        await hold(launch, true)
        await launch.queue.setLowPower(true)
        let job = await ask(.transcription, a, launch)
        // The offer needs something that would go on.
        _ = try await granted(launch, job)
        if !isBeforeLeaving {
            await launch.queue.setAppActive(false)
            await hold(launch, false)
            try await completed(system.runs[0])
            #expect(await launch.state(job) == .waiting(.lowPower))
            await hold(launch, true)
            await launch.queue.setAppActive(true)
        }
        await launch.queue.continueInLowPower()
        let run = try await granted(launch, job, isBeforeLeaving ? 0 : 1)
        await launch.queue.setAppActive(false)
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [true] && world.state.saved.contains { $0.job == job })
    }

    enum Rest: CaseIterable { case paused, missing }

    /// Nothing of it can go on, so the system is not kept waiting.
    @Test(arguments: Rest.allCases) func aRunThatNobodyCanGoOnWithEnds(_ rest: Rest) async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, .transcription)
        if rest == .paused { try await launch.queue.pause(job) } else {
            // The turn ends with the window. Then it is asked again.
            try await launch.queue.pause(job)
            await launch.transcription.become(.missing(nil))
            await hold(launch, false)
            try await completed(run)
            try await launch.queue.resume(job)
            try await launch.waits(job, .needsModel(nil))
        }
        await hold(launch, false)
        try await completed(run)
        #expect(run.completions == [false])
        if rest == .paused { try await launch.waits(job, .paused) }
    }

    /// Notification Centre, or a look at another app.
    @Test(arguments: WorkKind.allCases) func aQuickThereAndBackIsNotNoticed(_ kind: WorkKind) async throws {
        let launch = await launch()
        let (job, run) = try await away(launch, kind)
        for _ in 0..<5 {
            await launch.queue.setAppActive(true)
            await launch.queue.setAppActive(false)
        }
        await launch.queue.setAppActive(true)
        #expect(await launch.performers[kind.rawValue].interruptions.isEmpty)
        await hold(launch, false)
        try await launch.isDone()
        try await completed(run)
        #expect(system.runs.count == 1 && run.completions == [true])
        #expect(world.meter.events.count { $0.hasPrefix("load") } == 1)
        #expect(world.state.saved.contains { $0.job == job })
    }

    /// Begun anew, a search for speakers takes nothing back.
    @Test func progressNeverGoesBack() async throws {
        let run = BackgroundRun(hasGraphics: false), task = FakeScheduler.Run(UUID(), RunActivity(kind: .speakers, stage: .loading, number: 1, count: 1), false, world.meter, granted: { _ in }, expired: {})
        let one = WorkJobID(), two = WorkJobID()
        run.join(one)
        run.begin(task)
        run.report(nil)
        for fraction in [0.5, 0.1, .nan, 0.7] {
            run.moved(one, to: fraction)
            run.report(nil)
        }
        run.join(two)
        run.report(nil)
        run.ended(one, isDone: false)
        run.report(nil)
        // Tried again.
        run.join(one)
        run.report(nil)
        #expect(!run.isSuccess)
        run.ended(one, isDone: true)
        run.ended(two, isDone: true)
        run.report(nil)
        #expect(run.isSuccess)
        run.complete()
        run.complete()
        let state = task.state.withLock { $0 }
        #expect(state.reports.map(\.completed) == [0, 50, 70, 70, 100, 100, 300])
        #expect(state.reports.map(\.total) == [100, 100, 100, 200, 200, 300, 300])
        #expect(state.completions == [true])
    }

    // MARK: Any order

    @Test(arguments: UInt64(0)..<8) func anyOrderOfEverything(_ lane: UInt64) async throws {
        for number in UInt64(0)..<6 { try await anyOrder(lane * 1_000 + number) }
    }

    private func pieces(_ world: Installation) -> Int { world.meter.events.count { !$0.hasPrefix("load") && !$0.hasPrefix("close") } }

    private func anyOrder(_ seed: UInt64) async throws {
        var dice = RandomCommandTests.Dice(state: seed)
        let world = try Installation(), system = FakeScheduler(world.meter), ids = [a, b, c]
        world.add(a, b, c)
        system.state.withLock { ($0.grantsAtOnce, $0.offersGraphics) = (false, Bool.random(using: &dice)) }
        let launch = await Launch(world, wantsSpeakers: true, scheduler: system, rules: .allProved)
        await launch.summary.set { $0.uses = .gemma }
        var isActive = true, isRecording = false
        /// How many pieces had begun when the app was left without a task, or its task ended.
        var begun: Int?
        for _ in 0..<80 {
            let isOn = Bool.random(using: &dice), id = ids.randomElement(using: &dice)!
            let run = system.runs.randomElement(using: &dice), job = await launch.queue.snapshot().jobs.randomElement(using: &dice)?.id
            switch Int.random(in: 0..<14, using: &dice) {
            case 0, 1: _ = await ask(isOn ? .transcription : WorkKind.allCases.randomElement(using: &dice)!, id, launch)
            case 2, 3: if let run, !run.isGranted { run.grant() }
            case 4: if let run, run.isGranted { run.expire() }
            case 5, 6, 7:
                isActive = isOn
                await launch.queue.setAppActive(isOn)
            case 8:
                isRecording = isOn
                await launch.queue.setRecording(isOn)
            case 9: await launch.queue.setLowPower(isOn)
            case 10:
                world.isHot = isOn
                world.clock.pass()
            case 11: if let job { try? await isOn ? launch.queue.pause(job) : launch.queue.resume(job) }
            case 12: system.state.withLock { $0.refuses = isOn }
            default: for _ in 0..<Int.random(in: 1...40, using: &dice) { await Task.yield() }
            }
            // Off screen and without a task that is open nothing begins any more.
            if isActive || system.runs.contains(where: { $0.isGranted && $0.completions.isEmpty }) { begun = nil } else {
                if begun == nil { begun = pieces(world) }
                try await eventually("seed \(seed): what ran has stopped") {
                    await !launch.queue.snapshot().jobs.contains { switch $0.state { case .running, .preparing, .saving: true; default: false } }
                }
                let before = world.meter.events.filter { !$0.hasPrefix("close") }
                for _ in 0..<30 { await Task.yield() }
                #expect(world.meter.events.filter { !$0.hasPrefix("close") } == before, "seed \(seed)")
                // One can have had its leave a moment before.
                #expect(pieces(world) - (begun ?? 0) <= 1, "seed \(seed)")
            }
        }
        // The rest goes on on screen.
        world.isHot = false
        if isRecording { await launch.queue.setRecording(false) }
        await launch.queue.setAppActive(true)
        for job in await launch.queue.snapshot().jobs { try? await launch.queue.resume(job.id) }
        try await launch.isDone()
        world.clock.pass()
        // The system can begin a task late, also one that nobody wants any more. That one is completed too.
        try await eventually("seed \(seed): every task is completed", { "\(system.runs.map { ($0.isGranted, $0.isWithdrawn, $0.completions) })" }) {
            for run in system.runs where !run.isGranted { run.grant() }
            return system.runs.allSatisfy { !$0.completions.isEmpty }
        }
        #expect(system.runs.allSatisfy { $0.completions.count == 1 }, "seed \(seed)")
        #expect(world.meter.highest <= 1, "seed \(seed)")
        let saved = world.state.saved
        #expect(Set(saved).count == saved.count, "seed \(seed)")
    }
}
