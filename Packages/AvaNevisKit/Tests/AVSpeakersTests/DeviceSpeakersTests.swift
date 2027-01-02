import AVCore
import AVEncoding
@testable import AVSpeakers
import AVWork
import Foundation
import Synchronization
import Testing

/// The service with the real order. Only the engine and the library are made up.
@Suite(.timeLimit(.minutes(1))) final class DeviceSpeakersTests {
    private let id = RecordingID("one"), other = RecordingID("two")
    private let engine = StandInEngine(), second = StandInEngine(model: "second"), library = StandInLibrary(), gate = HeavyWorkGate()
    private let service: DeviceSpeakers
    private var order: Order

    private static func service(_ library: StandInLibrary, _ gate: HeavyWorkGate, _ engine: StandInEngine, _ second: StandInEngine) -> DeviceSpeakers {
        DeviceSpeakers(
            library: library, gate: gate, engines: [DownloadedEngine.communityOne: engine, DownloadedEngine.nemotron: second],
            device: SummaryDevice(model: "m", name: "iPhone", osVersion: "", appVersion: "")
        )
    }

    init() async {
        service = Self.service(library, gate, engine, second)
        order = await Order(service, gate)
        await service.setModel(DownloadedEngine.communityOne)
        await service.setAutomatic(true)
    }

    deinit { order.remove() }

    /// The app is opened anew on the same files. What was in memory is gone.
    private func reopened(isOn: Bool? = true, isActive: Bool = true) async -> (DeviceSpeakers, Order) {
        // The one before does nothing more.
        await self.order.queue.setRecording(true)
        let gate = HeavyWorkGate(), next = Self.service(library, gate, engine, second)
        let order = await Order(next, gate, root: order.root, isActive: isActive)
        await next.setModel(DownloadedEngine.communityOne)
        if let isOn { await next.setAutomatic(isOn) }
        return (next, order)
    }

    private func reaches(_ state: SpeakerJobState?, _ service: DeviceSpeakers? = nil) async {
        let service = service ?? self.service
        await eventually("The job is not \(String(describing: state))") { await service.jobState(for: id) == state }
    }

    /// It is over, on disk too, and nothing holds the device.
    private func isDone(_ order: Order? = nil) async {
        let order = order ?? self.order
        await eventually("Something is left: \(await order.queue.snapshot().jobs)") { await order.queue.snapshot().jobs.isEmpty && order.files.isEmpty }
        await eventually("The gate stays taken") { await gate.holder == nil }
    }

    private func job(_ id: RecordingID) async throws -> WorkJobID { try #require(await order.queue.job(.speakers, for: id)) }

    @Test func findsAndSaves() async throws {
        var updates = await service.jobUpdates().makeAsyncIterator()
        await engine.hold(true)
        await service.start(id, SpeakerRequest(speakers: 3))
        let job = try await job(id)
        #expect(order.files.count == 1)
        await reaches(.running(fraction: 0.42))
        await engine.hold(false)
        await isDone()
        await reaches(nil)
        let found = try #require(await library.saved.first)
        #expect(found.turns.count == 2 && found.sourceHash == "sha256:1" && found.facts.requestedSpeakers == 3 && found.facts.modelRevision == "rev")
        #expect(found.job == job)
        #expect(await engine.asked == [3])
        #expect(await engine.phrases == [[1..<2]])
        var seen: [SpeakerJobState?] = []
        while seen.last != .completed { seen.append(await updates.next()?.state) }
        #expect(seen.first == .preparing && seen.contains(.running(fraction: 0.42)) && !seen.contains(nil))
    }

    @Test func aCancelSavesNothingAndFreesTheDevice() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.cancel(id)
        #expect(await service.jobState(for: id) == nil)
        await isDone()
        #expect(await engine.running == 0)
        #expect(await library.saved.isEmpty)
        await reaches(nil)
    }

    /// No job runs that a restart would forget.
    @Test func aFullDiskRunsNothingAndSaysSo() async throws {
        try FileManager.default.createDirectory(at: order.root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: order.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: order.root.path) }
        await service.start(id, SpeakerRequest())
        guard case .failed(.storage(let text))? = await service.jobState(for: id) else {
            Issue.record("It is not said")
            return
        }
        #expect(text.contains("free storage"))
        #expect(await engine.asked.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: order.root.path)
        await service.start(id, SpeakerRequest())
        await isDone()
        #expect(await library.saved.count == 1)
    }

    // MARK: Waiting

    @Test func oneAfterTheOther() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.start(other, SpeakerRequest())
        await eventually("The second does not wait") { await service.jobState(for: other) == .waiting(.speakers) }
        await service.cancel(other)
        await engine.hold(false)
        await isDone()
        #expect(await engine.asked.count == 1)
    }

    enum Stop: CaseIterable { case recording, leaving, pause }

    @Test(arguments: Stop.allCases) func itStopsAtOnceAndBeginsAgainAfterwards(_ stop: Stop) async throws {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        let job = try await job(id)
        switch stop {
        case .recording: await order.queue.setRecording(true)
        case .leaving: await order.queue.setAppActive(false)
        case .pause: try await order.queue.pause(job)
        }
        await reaches(.waiting(stop == .recording ? .recording : stop == .leaving ? .appNotActive : .paused))
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.running == 0)
        await engine.hold(false)
        switch stop {
        case .recording: await order.queue.setRecording(false)
        case .leaving: await order.queue.setAppActive(true)
        case .pause: try await order.queue.resume(job)
        }
        await isDone()
        #expect(await engine.asked.count == 2)
        #expect(await library.saved.count == 1)
    }

    /// Nobody stopped it, and it would say so again each time.
    @Test func anEngineThatSaysItWasCancelledAndWasNotFails() async {
        await engine.fail(CancellationError())
        await service.start(id, SpeakerRequest())
        await eventually("It is tried for ever") { if case .failed? = await service.jobState(for: id) { true } else { false } }
        #expect(await engine.asked.count == 1)
        await engine.fail(nil)
    }

    /// Between the look at the transcript and the engine: nothing is loaded.
    @Test func aRecordingDuringThePreparationsLoadsNothing() async {
        await library.beforeSource { [queue = order.queue] in await queue.setRecording(true) }
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(.recording))
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.asked.isEmpty)
        await library.beforeSource(nil)
        await order.queue.setRecording(false)
        await isDone()
        #expect(await library.saved.count == 1)
    }

    @Test func aCancelWhileItWaitsEndsIt() async {
        await order.queue.setRecording(true)
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(.recording))
        await service.cancel(id)
        await order.queue.setRecording(false)
        #expect(await service.jobState(for: id) == nil)
        await isDone()
        #expect(await engine.asked.isEmpty)
    }

    // MARK: Over the end of the app

    @Test func whatWaitsIsDoneAfterARestart() async throws {
        await order.queue.setRecording(true)
        await service.start(id, SpeakerRequest(speakers: 4))
        let (next, order) = await reopened()
        await isDone(order)
        #expect(await engine.asked == [4])
        await reaches(nil, next)
    }

    /// The app ended after the save and before the job's file went.
    @Test func whatIsSavedNeverRunsAgain() async throws {
        await order.queue.setRecording(true)
        await service.start(id, SpeakerRequest())
        let job = try await job(id)
        await library.put(job)
        let (_, order) = await reopened()
        await isDone(order)
        #expect(await engine.asked.isEmpty)
        #expect(await library.saved.count == 1)
    }

    // MARK: The model

    @Test func withoutAChosenModelNothingIsFoundAndWhatWasAskedForWaits() async {
        await service.setModel(nil)
        #expect(await service.availability() == .needsSetup)
        #expect(await service.isWantedUnasked(for: id) == false)
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(.needsSetup))
        #expect(await engine.asked.isEmpty)
        await service.setModel(DownloadedEngine.communityOne)
        await isDone()
        #expect(await library.saved.count == 1)
    }

    // MARK: After the setup

    /// The download was started from one transcript, and the app was closed meanwhile.
    @Test(arguments: [false, true]) func whatFollowsTheSetupRunsOnceTheModelIsChosen(restarts: Bool) async {
        await service.setModel(nil)
        await service.start(id, SpeakerRequest(isAfterSetup: true))
        await reaches(.waiting(.needsSetup))
        guard restarts else {
            await service.setModel(DownloadedEngine.communityOne)
            await isDone()
            return #expect(await library.saved.count == 1)
        }
        let (_, order) = await reopened()
        await isDone(order)
        #expect(await library.saved.count == 1)
    }

    /// Also during a recording, when the list names another reason for the wait.
    @Test(arguments: [false, true]) func aDownloadThatCameToNothingDropsOnlyWhatFollowsIt(isRecording: Bool) async {
        await service.setModel(nil)
        await service.start(id, SpeakerRequest(isAfterSetup: true))
        await service.start(other, SpeakerRequest())
        await reaches(.waiting(.needsSetup))
        if isRecording {
            await order.queue.setRecording(true)
            await reaches(.waiting(.recording))
        }
        await service.dropAfterSetup(of: [DownloadedEngine.nemotron])
        #expect(await service.jobState(for: id) == nil)
        #expect(await order.queue.snapshot().jobs.map(\.recordingID) == [other])
        #expect(order.files.count == 1)
    }

    /// One transcript waits for the download. The other was sent to the model that is here, and
    /// only for its turn.
    @Test func aCancelledDownloadLeavesWhatWaitsForTheInstalledModel() async {
        await order.queue.setRecording(true)
        await service.setModel(nil)
        await service.start(other, SpeakerRequest(isAfterSetup: true, setupOf: DownloadedEngine.nemotron))
        await service.setModel(DownloadedEngine.communityOne)
        await service.start(id, SpeakerRequest(isAfterSetup: true, setupOf: DownloadedEngine.communityOne))
        await reaches(.waiting(.recording))
        await service.dropAfterSetup(of: [DownloadedEngine.nemotron])
        #expect(await order.queue.snapshot().jobs.map(\.recordingID) == [id])
        await order.queue.setRecording(false)
        await isDone()
        #expect(await library.saved.map(\.facts.model) == [SpeakerEngineName.model])
    }

    /// The file of a job from before it said which model it follows.
    @Test func withoutANamedModelWhatCouldRunNowStays() async {
        await order.queue.setRecording(true)
        await service.start(id, SpeakerRequest(isAfterSetup: true))
        await reaches(.waiting(.recording))
        await service.dropAfterSetup(of: [DownloadedEngine.nemotron])
        #expect(await order.queue.snapshot().jobs.map(\.recordingID) == [id])
    }

    /// The same transcript was sent to the installed model instead of waiting any longer.
    @Test func whatIsSentToAnotherModelFollowsThatOne() async {
        await order.queue.setRecording(true)
        await service.start(id, SpeakerRequest(isAfterSetup: true, setupOf: DownloadedEngine.nemotron))
        await service.start(id, SpeakerRequest(isAfterSetup: true, setupOf: DownloadedEngine.communityOne))
        await reaches(.waiting(.recording))
        await service.dropAfterSetup(of: [DownloadedEngine.nemotron])
        #expect(await order.queue.snapshot().jobs.map(\.recordingID) == [id])
        await service.dropAfterSetup(of: [DownloadedEngine.communityOne])
        #expect(await order.queue.snapshot().jobs.isEmpty)
    }

    /// It was transcribed again before the download ended: the labels are for the text that is there now.
    @Test(arguments: [false, true]) func aNewTextMeanwhileGetsTheLabels(whileItLooks: Bool) async {
        await service.setModel(nil)
        await service.start(id, SpeakerRequest(isAfterSetup: true, setupOf: DownloadedEngine.communityOne))
        await reaches(.waiting(.needsSetup))
        if whileItLooks { await engine.hold(true) } else { await library.set(hash: "sha256:2") }
        await service.setModel(DownloadedEngine.communityOne)
        if whileItLooks {
            await reaches(.running(fraction: 0.42))
            await library.set(hash: "sha256:2")
            await engine.hold(false)
        }
        await isDone()
        #expect(await library.saved.map(\.sourceHash) == ["sha256:2"])
    }

    @Test func aDeletedRecordingGetsNothingAfterTheSetup() async {
        await service.setModel(nil)
        await service.start(id, SpeakerRequest(isAfterSetup: true))
        await reaches(.waiting(.needsSetup))
        await order.queue.recordingWasDeleted(id)
        await service.setModel(DownloadedEngine.communityOne)
        await isDone()
        #expect(await engine.asked.isEmpty)
    }

    /// Nobody asked about the text, only for the setup, so nothing is said about it.
    @Test(arguments: [SpeakerSaveError.notLabelable, nil]) func aTextThatTakesNoSpeakersEndsItWithoutAWord(problem: SpeakerSaveError?) async {
        await service.setModel(nil)
        await service.start(id, SpeakerRequest(isAfterSetup: true))
        await reaches(.waiting(.needsSetup))
        if let problem { await library.refuseSource(problem) } else { await library.set(hash: nil) }
        await service.setModel(DownloadedEngine.communityOne)
        await isDone()
        await reaches(nil)
        #expect(await engine.asked.isEmpty)
    }

    @Test func theChosenModelFindsTheSpeakersAndIsNamed() async throws {
        await service.setModel(DownloadedEngine.nemotron)
        await service.start(id, SpeakerRequest())
        await isDone()
        #expect(await engine.asked.isEmpty)
        #expect(await library.saved.map(\.facts.model) == ["second"])
        await service.setModel(DownloadedEngine.communityOne)
        await service.start(id, SpeakerRequest())
        await eventually("The first is not used again") { await library.saved.map(\.facts.model) == ["second", SpeakerEngineName.model] }
    }

    @Test func aRunEndsWithItsOwnModel() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.setModel(DownloadedEngine.nemotron)
        await engine.hold(false)
        await isDone()
        #expect(await library.saved.map(\.facts.model) == [SpeakerEngineName.model])
        #expect(await second.asked.isEmpty)
    }

    @Test(arguments: [DownloadedEngine.nemotron, ModelID(rawValue: "unknown")]) func aModelThatIsNotThereIsNeverReplacedByTheOther(_ model: ModelID) async throws {
        await second.set(ready: false)
        #expect(await service.availability() == .ready)
        await service.setModel(model)
        #expect(await service.availability() == .needsSetup)
        #expect(await service.isWantedUnasked(for: id) == false)
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(.needsSetup))
        #expect(await order.queue.snapshot().jobs.map(\.state) == [.waiting(.needsModel(model == DownloadedEngine.nemotron ? ModelID(rawValue: "second") : model))])
        #expect(await engine.asked.isEmpty)
        #expect(await gate.holder == nil)
        guard model == DownloadedEngine.nemotron else { return }
        await second.set(ready: true)
        await isDone()
        #expect(await library.saved.map(\.facts.model) == ["second"])
    }

    /// It was there when the turn came, and its files turn out not to be.
    @Test func aModelThatIsGoneAtTheLoadIsWaitedFor() async {
        await engine.fail(SpeakerEngineError.notInstalled)
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(.needsSetup))
        await engine.fail(nil)
        await engine.set(ready: false)
        await engine.set(ready: true)
        await isDone()
        #expect(await library.saved.count == 1)
    }

    // MARK: By itself

    /// As the transcription does between saving a transcript and removing its own job.
    private func transcriptWasSaved() async { #expect(await order.queue.transcriptWasSaved(for: id)) }

    @Test func startsByItselfOnlyWhenSetUpAndOnlyOnce() async {
        await engine.set(ready: false)
        await transcriptWasSaved()
        await isDone()
        await engine.set(ready: true)
        await transcriptWasSaved()
        await transcriptWasSaved()
        await isDone()
        #expect(await library.saved.count == 1)
        await transcriptWasSaved()
        await isDone()
        #expect(await engine.asked.count == 1)
    }

    /// "Check files" in Settings, just while a transcript is saved, also when the app ends meanwhile.
    @Test(arguments: [false, true]) func aTranscriptSavedWhileTheModelIsCheckedGetsItsSpeakers(restarts: Bool) async {
        await engine.set(checking: true)
        await transcriptWasSaved()
        #expect(order.files.count == 1)
        var order = order
        if restarts { (_, order) = await reopened() }
        #expect(await engine.asked.isEmpty)
        await engine.set(checking: false)
        await isDone(order)
        #expect(await library.saved.count == 1)
    }

    /// The check says that the model is not there: nobody asked, so nobody hears of it.
    @Test func aCheckThatFindsNoModelEndsWhatNobodyAskedFor() async {
        await engine.set(checking: true)
        await transcriptWasSaved()
        await engine.set(ready: false)
        await engine.set(checking: false)
        await isDone()
        #expect(await engine.asked.isEmpty)
        await reaches(nil)
    }

    /// The app reads its settings after the order.
    @Test func beforeTheSettingsAreKnownNothingStartsAndNothingIsDropped() async {
        await order.queue.setRecording(true)
        await transcriptWasSaved()
        let (next, order) = await reopened(isOn: nil)
        await reaches(.preparing, next)
        #expect(await next.isWantedUnasked(for: other))
        #expect(await engine.asked.isEmpty)
        await next.setAutomatic(true)
        await isDone(order)
        #expect(await library.saved.count == 1)
    }

    @Test func switchedOffOnlyATapStartsIt() async {
        await service.setAutomatic(false)
        await transcriptWasSaved()
        await isDone()
        #expect(await engine.asked.isEmpty)
        await service.start(id, SpeakerRequest())
        await isDone()
        #expect(await library.saved.count == 1)
    }

    @Test(arguments: [false, true]) func switchingOffDropsWhatWaitsUnaskedAndNothingElse(afterARestart: Bool) async {
        await order.queue.setRecording(true)
        await transcriptWasSaved()
        await service.start(other, SpeakerRequest())
        await reaches(.waiting(.recording))
        if afterARestart {
            let (_, order) = await reopened(isOn: false)
            await isDone(order)
        } else {
            await service.setAutomatic(false)
            await reaches(nil)
            #expect(await service.jobState(for: other) == .waiting(.recording))
            await order.queue.setRecording(false)
            await isDone()
        }
        #expect(await engine.asked.count == 1)
    }

    @Test func switchingOffLetsTheRunningOneFinish() async {
        await engine.hold(true)
        await transcriptWasSaved()
        await reaches(.running(fraction: 0.42))
        await service.setAutomatic(false)
        await engine.hold(false)
        await isDone()
        #expect(await library.saved.count == 1)
    }

    /// Somebody asks for what began unasked: from then on it does not go without a word.
    @Test func whatIsAskedForWhileItRunsUnaskedStays() async {
        await library.beforeSource { [service, id] in
            await service.start(id, SpeakerRequest())
            await service.setAutomatic(false)
        }
        await transcriptWasSaved()
        await eventually("Nothing was saved") { await library.saved.count == 1 }
        await isDone()
    }

    /// The library knows of the new transcription, and the order does not yet, or not any more.
    @Test(arguments: [false, true]) func aTranscriptThatIsAboutToBeReplacedIsWaitedFor(_ isAutomatic: Bool) async {
        await library.set(beingReplaced: true)
        let wasRead = Mutex(false)
        await library.beforeSource { wasRead.withLock { $0 = true } }
        if isAutomatic { await transcriptWasSaved() } else { await service.start(id, SpeakerRequest()) }
        await eventually("It was not tried") { wasRead.withLock { $0 } }
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await service.jobState(for: id) == .preparing)
        #expect(await engine.asked.isEmpty)
        await library.set(beingReplaced: false)
        await order.queue.readinessChanged(.speakers)
        await isDone()
        #expect(await library.saved.count == 1)
    }

    // MARK: Changes and failures

    @Test func aNewTranscriptMeanwhileIsWorkedOnInstead() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await library.set(hash: "sha256:2")
        await engine.hold(false)
        await isDone()
        #expect(await library.saved.map(\.sourceHash) == ["sha256:2"])
    }

    /// Twice and no more, or a transcript that is changed again and again keeps the engine busy.
    @Test(arguments: [false, true]) func everNewTranscriptsEndIt(_ isAutomatic: Bool) async {
        await library.changeAtSaves(5)
        if isAutomatic { await transcriptWasSaved() } else { await service.start(id, SpeakerRequest()) }
        // Nobody asked for the other one, so it ends without a word.
        await eventually("It did not run") { await engine.asked.count == 2 }
        await reaches(isAutomatic ? nil : .failed(.transcriptChanged))
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.asked.count == 2)
        #expect(await library.saved.isEmpty)
        // A failure stays on the list, over a restart too.
        #expect(order.files.count == (isAutomatic ? 0 : 1))
        let (next, _) = await reopened()
        await reaches(isAutomatic ? nil : .failed(.transcriptChanged), next)
    }

    /// A transcription that somebody asked for meanwhile does not count as a change.
    @Test func aTranscriptThatIsBeingMadeIsNotCounted() async throws {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        let transcription = SavedTranscription(id: WorkJobID(), recordingID: id, sequence: 1)
        await library.set(beingReplaced: true)
        await order.queue.transcriptionJoined(transcription)
        await engine.hold(false)
        await reaches(.waiting(.transcript))
        #expect(await engine.asked.count == 1)
        await library.set(beingReplaced: false)
        await library.changeAtSaves(1)
        await order.queue.transcriptionEnded(transcription.id, .done)
        await isDone()
        #expect(await library.saved.count == 1)
        #expect(await engine.asked.count == 3)
    }

    /// The timings of a long recording take a while to read, and only a run needs them.
    @Test func onlyARunReadsTheTimings() async {
        await library.changeAtSaves(1)
        await service.start(id, SpeakerRequest())
        await isDone()
        #expect(await engine.asked.count == 2)
        #expect(await library.sourceReads == 2)
    }

    @Test func theSecondRunCanBeCancelled() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await library.changeAtSaves(1)
        await engine.hold(false, thenHoldAfter: 1)
        await eventually("It does not run again") { await engine.asked.count == 2 }
        await service.cancel(id)
        #expect(await service.jobState(for: id) == nil)
        await isDone()
        #expect(await library.saved.isEmpty)
    }

    @Test func anAnswerAboutNamesCountsForItsTranscriptOnly() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest(replacement: ReplacementAnswer(choice: .replace, stamp: "s")))
        await reaches(.running(fraction: 0.42))
        await library.set(hash: "sha256:2")
        await engine.hold(false)
        await reaches(.failed(.transcriptChanged))
        #expect(await library.saved.isEmpty)
        #expect(await engine.asked.count == 1)
    }

    @Test func failuresAreSaidInWords() async {
        for (error, failure) in [
            (SpeakerEngineError.failed("It stopped.") as any Error, SpeakerFailure.engine("It stopped.")),
            (CocoaError(.coderInvalidValue), .engine(ErrorReason.text(CocoaError(.coderInvalidValue)))),
        ] {
            await engine.fail(error)
            await service.start(id, SpeakerRequest())
            await reaches(.failed(failure))
        }
        await engine.fail(nil)
        await library.refuse(LibraryError.replacementNotAnswered(id))
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.transcriptChanged))
        await library.refuse(LibraryError.writeFailed("The disk is full."))
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.storage("The disk is full.")))
        await library.refuseSource(SpeakerSaveError.notLabelable)
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.notLabelable))
        await library.refuseSource(nil)
        await library.set(hash: nil)
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.noTranscript))
        #expect(await gate.holder == nil)
        #expect(await order.queue.snapshot().jobs.count == 1 && order.files.count == 1)
    }

    @Test func everyFailureIsTheSameAfterItWasKept() {
        for failure in [SpeakerFailure.noTranscript, .transcriptChanged, .notLabelable, .engine("a"), .storage("b")] {
            #expect(SpeakerFailure(failure.kept()) == failure)
        }
    }
}

/// What stands between the app and FluidAudio, without its models.
@Suite struct SpeakerEngineTests {
    /// A folder that does not load is not deleted, and nothing is fetched in its place.
    @Test func aBrokenFolderStaysAsItIsAndNothingIsDownloaded() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "speakers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: SpeakerEngineError.missingFile("Segmentation.mlmodelc")) { try SpeakerRuntime(folder: folder) }
        #expect(SpeakerRuntime.isOffline)
        for name in SpeakerRuntime.requiredFiles { try Data("broken".utf8).write(to: folder.appending(path: name)) }
        #expect(throws: (any Error).self) { try SpeakerRuntime(folder: folder) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == SpeakerRuntime.requiredFiles.sorted())
    }

    /// The same for the other engine, in both of its folders.
    @Test func brokenNemotronFoldersStayAsTheyAre() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "speakers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let own = root.appending(path: "own"), shared = root.appending(path: "shared")
        for folder in [own.appending(path: "split"), shared] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        #expect(throws: SpeakerEngineError.missingFile(NemotronRuntime.requiredFiles[0])) { try NemotronRuntime(folder: own, voices: shared) }
        for name in NemotronRuntime.requiredFiles { try Data("broken".utf8).write(to: own.appending(path: name)) }
        #expect(throws: SpeakerEngineError.missingFile(SpeakerRuntime.filterbank)) { try NemotronRuntime(folder: own, voices: shared) }
        for name in SpeakerRuntime.requiredFiles { try Data("broken".utf8).write(to: shared.appending(path: name)) }
        #expect(throws: SpeakerEngineError.damagedParameters) { try NemotronRuntime(folder: own, voices: shared) }
        #expect(SpeakerRuntime.isOffline)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: own.path).sorted() == (NemotronRuntime.requiredFiles + ["split"]).sorted())
        #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path).sorted() == SpeakerRuntime.requiredFiles.sorted())
    }

    @Test func nemotronTakesOnlyWholeNumbers() throws {
        func data(_ values: [Float]) -> Data { values.withUnsafeBytes { Data($0) } }
        #expect(try NemotronRuntime.numbers(data([1, -0.5]), 2) == [1, -0.5])
        #expect(throws: SpeakerEngineError.damagedParameters) { try NemotronRuntime.numbers(data([1]), 2) }
        for broken in [Float.nan, .infinity] {
            #expect(throws: SpeakerEngineError.damagedParameters) { try NemotronRuntime.numbers(data([1, broken]), 2) }
        }
    }

    @Test func anAskedForNumberKeepsThoseWhoSpeakMost() {
        let turns = [(0.0, 9.0, 4), (9, 10, 1), (10, 14, 2), (14, 15, 1), (15, 15.5, 7)].map { SpeakerTurn(start: $0.0, end: $0.1, voice: $0.2) }
        #expect(NemotronRuntime.most(2, of: turns).map(\.voice) == [4, 2])
        #expect(NemotronRuntime.most(9, of: turns) == turns)
        #expect(NemotronRuntime.most(nil, of: turns) == turns)
    }

    @Test func noTurnGoesPastTheEndOfTheRecording() {
        let turns = [SpeakerTurn(start: 0, end: 1.01, voice: 0), SpeakerTurn(start: 1, end: 1.01, voice: 1)]
        #expect(NemotronRuntime.within(1, turns) == [SpeakerTurn(start: 0, end: 1, voice: 0)])
    }

    @Test func damagedParametersAreRefused() {
        for text in ["", "{}", #"{"tensors": {"psi": {"data_base64": "AAAA"}}}"#] {
            #expect(throws: SpeakerEngineError.damagedParameters) { try SpeakerRuntime.variances(Data(text.utf8)) }
        }
    }

    /// Two readers at different places get the same samples as one from start to end.
    @Test func samplesAreReadInPiecesFromTwoPlaces() throws {
        final class Ramp: AudioFileReader {
            let format = PCMFormat(sampleRate: 16_000, channels: 1), frameCount: Int64 = 16_000 * 200
            var position: Int64 = 0
            func seek(toFrame frame: Int64) { position = frame }
            func read(maxFrames: Int) -> [Int16] {
                let end = min(frameCount, position + Int64(maxFrames))
                defer { position = end }
                return (position..<end).map { Int16($0 / 1_600) }
            }
            func close() {}
        }
        let samples = try SpeechSamples(Ramp())
        #expect(samples.sampleCount == 3_200_000)
        func copy(_ offset: Int, _ count: Int) throws -> [Float] {
            try [Float](unsafeUninitializedCapacity: count) { buffer, filled in
                try samples.copySamples(into: buffer.baseAddress!, offset: offset, count: count)
                filled = count
            }
        }
        for start in stride(from: 0, to: 3_000_000, by: 370_000) {
            for offset in [start + 150_000, start] {
                let read = try copy(offset, 160_000)
                // Away from the steps of the ramp, where the filter rings.
                for index in stride(from: 800, to: 160_000, by: 1_600) {
                    let place = (offset + index) / 1_600 * 1_600 + 800 - offset
                    guard place < read.count, offset + place < samples.sampleCount else { continue }
                    #expect(abs(read[place] - Float((offset + place) / 1_600) / 32_768) < 0.000_05)
                }
            }
        }
        #expect(try copy(3_200_000 - 10, 100).suffix(90).allSatisfy { $0 == 0 })
    }

    @Test func readingFailsOnceCancelled() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var sample: Float = 0
            try SpeechSamples(Empty()).copySamples(into: &sample, offset: 0, count: 1)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private final class Empty: AudioFileReader {
        let format = PCMFormat(sampleRate: 48_000, channels: 1), frameCount: Int64 = 0
        func seek(toFrame frame: Int64) {}
        func read(maxFrames: Int) -> [Int16] { [] }
        func close() {}
    }
}
