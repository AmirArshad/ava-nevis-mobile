import AVCore
import Foundation
import Testing
@testable import AVWork

/// What is on disk, read again: after a kill at any moment, damaged, from a later version, or
/// without access.
@Suite(.timeLimit(.minutes(3))) struct RestartTests {
    private let world: Installation
    private let a = RecordingID("a"), b = RecordingID("b"), c = RecordingID("c")

    init() throws {
        world = try Installation()
        world.add(a, b, c)
    }

    private func url(_ id: WorkJobID) -> URL { world.root.appendingPathComponent("\(id.rawValue.uuidString).json") }

    // MARK: Killed

    /// Everything that a kill can leave behind ends in one transcript, one set of speakers and one
    /// summary, whatever had happened by then.
    @Test func aKillAfterAnyWriteLosesNothingAndRunsNothingTwice() async throws {
        world.recordKills()
        let launch = await Launch(world, active: false, wantsSpeakers: true)
        let first = await launch.transcribe(a), second = await launch.transcribe(b)
        let summary = await launch.queue.add(.summary, for: a, WorkRequest(), origin: .person)
        try await eventually("they are ready") { await launch.job(first)?.isNext == true }
        try await launch.queue.doNext(second)
        try await launch.queue.pause(first)
        try await launch.queue.resume(first)
        await launch.queue.setAppActive(true)
        try await launch.isDone()

        let kills = world.recordedKills
        #expect(kills.count > 25)
        for (number, kill) in kills.enumerated() {
            let after = try Installation(kill.state, files: kill.files)
            let next = await Launch(after, wantsSpeakers: true)
            // As the app does: a transcript that was saved without its last step is finished.
            for job in kill.state.transcriptions where kill.state.saved.contains(where: { $0.job == job.key }) {
                await next.transcription.finishSaved(SavedTranscription(id: job.key, recordingID: job.value.recording, sequence: job.value.sequence))
            }
            for job in await next.queue.snapshot().jobs { try? await next.queue.resume(job.id) }
            try await next.isDone()
            let state = after.state
            let wasAsked = { (id: WorkJobID) in kill.files["\(id.rawValue.uuidString).json"] != nil || kill.state.saved.contains { $0.job == id } }
            for (recording, job) in [(a, first), (b, second)] where kill.state.transcriptions[job] != nil || wasAsked(job) {
                #expect(state.results(.transcription, of: recording).map(\.job) == [job], "kill \(number)")
                #expect(state.results(.speakers, of: recording).count == 1, "kill \(number)")
            }
            if wasAsked(summary) { #expect(state.results(.summary, of: a).map(\.job) == [summary], "kill \(number)") }
            #expect(after.files.isEmpty && state.transcriptions.isEmpty && after.meter.highest <= 1, "kill \(number)")
        }
    }

    @Test func aSummarySavedJustBeforeAKillIsNotMadeAgain() async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: a, job: WorkJobID())) }
        let launch = await Launch(world, active: false)
        let job = await launch.queue.add(.summary, for: a, WorkRequest(), origin: .person)
        world.change { $0.saved.append(.init(kind: .summary, recording: a, job: job)) }
        // Not even on screen.
        let next = await Launch(world, active: false)
        try await next.isDone()
        #expect(await next.summary.performed.isEmpty && world.files.isEmpty)
    }

    @Test(arguments: [WorkKind.speakers, .summary]) func aJobThatKeepsEndingTheAppIsGivenUp(_ kind: WorkKind) async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: a, job: WorkJobID())) }
        let job = await Launch(world, active: false).queue.add(kind, for: a, WorkRequest(), origin: .person)
        for _ in 0..<WorkQueue.maximumStarts {
            // Each a disk of its own, for the killed one still works in this test.
            let killed = try Installation(world.state, files: world.files)
            let launch = await Launch(killed, active: false)
            await launch.performers[kind.rawValue].set { $0.isHeld = true }
            await launch.queue.setAppActive(true)
            try await launch.runs(job)
            for (name, data) in killed.files { try data.write(to: world.root.appendingPathComponent(name)) }
            await launch.performers[kind.rawValue].set { $0.isHeld = false }
            try await launch.isDone()
        }
        #expect(try world.json(job)["starts"] as? Int == WorkQueue.maximumStarts)
        let last = await Launch(world)
        try await eventually("it is given up") {
            if case .failed(let why)? = await last.state(job) { why.code == "REPEATEDLY_INTERRUPTED" } else { false }
        }
        #expect(world.meter.events.isEmpty)
        try await last.isDone()
        // The person may try again.
        try await last.queue.retry(job)
        try await last.isDone()
        #expect(world.state.results(kind, of: a).count == 1)
    }

    @Test func anOrderlyStopOrASavedPieceIsNoReasonToGiveUp() async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: a, job: WorkJobID())) }
        let launch = await Launch(world)
        await launch.speakers.set { $0.isHeld = true }
        let job = await launch.queue.add(.speakers, for: a, WorkRequest(), origin: .person)
        for _ in 0...WorkQueue.maximumStarts {
            try await launch.runs(job)
            #expect(try world.json(job)["starts"] as? Int == 1)
            await launch.queue.setAppActive(false)
            try await launch.waits(job, .leftApp)
            #expect(try world.json(job)["starts"] as? Int == 0)
            await launch.queue.setAppActive(true)
        }
        await launch.speakers.set { $0.isHeld = false }
        try await launch.isDone()
    }

    // MARK: Files that say little

    /// The first launch after build 7, and a kill between the job file and the order file.
    @Test func transcriptionsWithoutAnOrderFileGoToTheEndAsTheyWereAsked() async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: c, job: WorkJobID())) }
        let known = await Launch(world, active: false).queue.add(.summary, for: c, WorkRequest(), origin: .person)
        let first = world.newTranscription(of: b), second = world.newTranscription(of: a)
        let launch = await Launch(world, active: false)
        #expect(await launch.queue.snapshot().jobs.map(\.id) == [known, first.id, second.id])
        #expect(world.files.count == 3)
        // And then it stays so.
        #expect(await Launch(world, active: false).queue.snapshot().jobs.map(\.id) == [known, first.id, second.id])
    }

    @Test func anOrderFileWithoutItsTranscriptionGoes() async throws {
        let launch = await Launch(world, active: false)
        let job = await launch.transcribe(a)
        world.change { $0.transcriptions[job] = nil }
        #expect(await Launch(world).queue.snapshot().jobs.isEmpty)
        #expect(world.files.isEmpty)
    }

    /// The failure was written, and the app ended before the job file knew: that one is the truth.
    @Test func aTranscriptionThatItsOwnFileCallsUnfinishedRuns() async throws {
        let launch = await Launch(world, active: false)
        let job = await launch.transcribe(a)
        await launch.queue.transcriptionEnded(job, .failed(WorkFailure(code: "X", remedy: .retry)))
        let next = await Launch(world)
        try await next.isDone()
        #expect(world.state.results(.transcription, of: a).map(\.job) == [job])
        #expect(await next.queue.snapshot().jobs.isEmpty)
    }

    @Test func damagedFiles() async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: b, job: WorkJobID())) }
        let launch = await Launch(world, active: false)
        let transcription = await launch.transcribe(a)
        let summary = await launch.queue.add(.summary, for: b, WorkRequest(), origin: .person)
        try await launch.queue.pause(transcription)
        for id in [transcription, summary] { try Data("{".utf8).write(to: url(id)) }
        let next = await Launch(world, active: false)
        // The transcription loses its place and nothing else. The summary is told of once.
        #expect(await next.queue.snapshot().jobs.map(\.id) == [transcription])
        #expect(await next.queue.snapshot().hasSetAside)
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.root.appendingPathComponent("damaged").path) == [url(summary).lastPathComponent])
        let last = await Launch(world)
        // Said until somebody has seen it, and then never again. The file stays.
        #expect(await last.queue.snapshot().hasSetAside)
        await last.queue.setAsideWasSeen()
        #expect(await !last.queue.snapshot().hasSetAside)
        try await last.isDone()
        #expect(await !Launch(world).queue.snapshot().hasSetAside)
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.root.appendingPathComponent("damaged").path).count == 1)
        #expect(world.state.results(.transcription, of: a).map(\.job) == [transcription])
    }

    @Test func aFileOfALaterVersionIsLeftAloneAndNotRun() async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: b, job: WorkJobID())) }
        let launch = await Launch(world, active: false)
        let transcription = await launch.transcribe(a)
        let summary = await launch.queue.add(.summary, for: b, WorkRequest(), origin: .person)
        for id in [transcription, summary] { try Data(#"{"version":2}"#.utf8).write(to: url(id)) }
        let before = world.files
        let next = await Launch(world)
        #expect(await next.state(transcription) == .waiting(.paused))
        #expect(await next.job(transcription)?.canPause == false)
        await #expect(throws: WorkQueueError.notSaved) { try await next.queue.resume(transcription) }
        await #expect(throws: WorkQueueError.notSaved) { try await next.queue.pause(transcription) }
        let other = await next.transcribe(c)
        try await eventually("the other is done") { await next.job(other) == nil }
        #expect(await next.state(summary) == nil)
        #expect(await next.transcription.performed == [other])
        #expect(world.files == before)
        try await next.queue.cancel(transcription)
        #expect(world.state.transcriptions.isEmpty && world.files == before)
    }

    // MARK: Without access

    enum Refused: CaseIterable, Sendable { case orderFile, orderFolder, transcriptions }

    @Test(arguments: Refused.allCases) func withoutAccessNothingIsChangedUntilTheNextOpening(_ refused: Refused) async throws {
        let first = await Launch(world, active: false)
        let job = await first.transcribe(a)
        let orphan = WorkJobID()
        try Data("{".utf8).write(to: url(orphan))
        let before = world.files
        let launch = await Launch(world, starts: false)
        let path = refused == .orderFile ? url(job).path : world.root.path
        if refused == .transcriptions { await launch.transcription.set { $0.cannotRead = true } } else {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        }
        var news = await launch.queue.snapshots().makeAsyncIterator()
        #expect(await news.next()?.isUnreadable == false)
        #expect(await launch.queue.start() == false)
        #expect(await news.next()?.isUnreadable == true)
        #expect(await launch.queue.snapshot().isUnreadable)
        // Asked for meanwhile, opened again, a transcription tells of itself: all without a change.
        let summary = await launch.queue.add(.summary, for: b, WorkRequest(), origin: .person)
        guard case .failed? = await launch.state(summary) else {
            Issue.record("It does not say so")
            return
        }
        #expect(await launch.queue.transcriptWasSaved(for: a) == false)
        await launch.queue.setAppActive(false)
        await launch.queue.setAppActive(true)
        #expect(await launch.queue.snapshot().isUnreadable)
        #expect(await world.gate.tryAcquire(owner: "transcription", for: job) == nil)
        await launch.transcription.set { $0.cannotRead = false }
        if refused != .transcriptions { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        #expect(world.files == before && world.meter.events.isEmpty)

        await launch.queue.setAppActive(false)
        await launch.queue.setAppActive(true)
        #expect(await !launch.queue.snapshot().isUnreadable)
        try await launch.isDone()
        #expect(world.state.results(.transcription, of: a).map(\.job) == [job])
        #expect(await launch.queue.snapshot().hasSetAside)
    }

    /// The transcriptions' own files are refused while a job runs: every kind stops after its
    /// piece, the model goes, and all goes on once they can be read.
    @Test(arguments: [true, false]) func transcriptionsWithoutAccessStopEverything(isActive: Bool) async throws {
        world.change { $0.saved.append(.init(kind: .transcription, recording: b, job: WorkJobID())) }
        let launch = await Launch(world)
        await launch.transcription.set { $0.isHeld = true }
        let job = await launch.transcribe(a)
        let summary = await launch.queue.add(.summary, for: b, WorkRequest(), origin: .person)
        try await launch.runs(job)
        await launch.queue.transcriptionsCanBeRead(false)
        await launch.queue.setAppActive(isActive)
        await launch.transcription.set { $0.isHeld = false }
        try await eventually("the model is gone") { await world.gate.holder == nil && world.meter.isEmpty }
        #expect(world.meter.events == ["load transcription", "transcription a 0", "close transcription"])
        let snapshot = await launch.queue.snapshot()
        #expect(snapshot.isUnreadable && snapshot.jobs.map(\.id) == [job, summary])

        await launch.queue.setAppActive(true)
        #expect(await world.gate.holder == nil)
        await launch.queue.transcriptionsCanBeRead(true)
        #expect(await !launch.queue.snapshot().isUnreadable)
        try await launch.isDone()
        #expect(world.state.results(.summary, of: b).map(\.job) == [summary])
    }

    /// The service could read again before the app is opened anew.
    @Test func theFirstReadingIsTriedAgainWhenTheTranscriptionsCanBeRead() async throws {
        let job = await Launch(world, active: false).transcribe(a)
        let launch = await Launch(world, starts: false)
        await launch.transcription.set { $0.cannotRead = true }
        #expect(await launch.queue.start() == false)
        await launch.transcription.set { $0.cannotRead = false }
        await launch.queue.transcriptionsCanBeRead(true)
        try await eventually("it is done") { world.state.results(.transcription, of: a).map(\.job) == [job] }
        #expect(await !launch.queue.snapshot().isUnreadable)
    }
}
