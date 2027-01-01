import AVCore
import AVIntents
import Foundation
import Testing

private struct CannotOpen: Error {}

@Suite struct StartTests {
    @Test func startHandsTheRequestToTheRecordScreen() async {
        for audioOnly in [nil, true, false] as [Bool?] {
            let app = ActionsDouble(.idle)
            #expect(await RecordingCommands(app).start(audioOnly: audioOnly) == .started)
            #expect(await app.calls == ["requestStart \(audioOnly.map(String.init) ?? "setting")"])
        }
    }

    @Test(arguments: allPhases.filter { $0 != .idle })
    func anOpenRecordingIsLeftAlone(_ phase: RecorderPhase) async {
        let app = ActionsDouble(phase)
        #expect(await RecordingCommands(app).start(audioOnly: true) == .alreadyOpen(phase))
        #expect(await app.calls.isEmpty)
    }

    /// Only arriving audio may be called recording.
    @Test(arguments: [
        (RecordingStartOutcome.recording, RecordingReply.started),
        (.openWithoutAudio, .startedWithoutAudio),
        (.waitingInApp, .startWaitsInApp),
        (.notShown, .startNotShown),
        (.waitsForUnlock, .startWaitsForUnlock),
        (.alreadyStarting, .busy(.starting)),
        (.needsSetup, .startNeedsSetup),
        (.alreadyOpen(.paused), .alreadyOpen(.paused)),
    ])
    func theAnswerSaysWhatReallyHappened(_ outcome: RecordingStartOutcome, _ reply: RecordingReply) async {
        let app = ActionsDouble(.idle)
        await app.set(start: outcome)
        #expect(await RecordingCommands(app).start(audioOnly: nil) == reply)
    }
}

@Suite struct StopTests {
    @Test(arguments: openPhases + [.stopping])
    func stopSavesThroughTheSharedActionOnce(_ phase: RecorderPhase) async throws {
        let app = ActionsDouble(phase)
        let reply = try await RecordingCommands(app).stop()
        #expect(reply == .saved(65))
        #expect(reply.savedDuration == 65)
        #expect(await app.calls == ["stop"])
    }

    @Test func nothingRecordingIsSaidAndNothingIsCalled() async throws {
        let app = ActionsDouble(.idle)
        let reply = try await RecordingCommands(app).stop()
        #expect(reply == .nothingRecording)
        #expect(reply.savedDuration == nil)
        #expect(await app.calls.isEmpty)
    }

    @Test func aDiscardThatIsRunningIsNotDisturbed() async throws {
        let app = ActionsDouble(.cancelling)
        #expect(try await RecordingCommands(app).stop() == .busy(.cancelling))
        #expect(await app.calls.isEmpty)
    }

    @Test func aRecordingThatEndedByItselfIsNotReportedAsAnOrdinaryStop() async throws {
        let app = ActionsDouble(.stopping)
        await app.set(stop: .success(.init(recordingID: RecordingID("a"), duration: 5, endReason: .storageFull)))
        #expect(try await RecordingCommands(app).stop() == .savedEndedEarly(5))
    }

    @Test func aFailedSaveIsAnErrorThatSaysTheAudioIsKept() async {
        let app = ActionsDouble(.recording)
        await app.set(stop: .failure(.saveFailed("disk")))
        await #expect(throws: RecordingIntentError.notSaved) { try await RecordingCommands(app).stop() }
        #expect(String(localized: RecordingIntentError.notSaved.localizedStringResource).contains("kept"))
    }

    @Test(arguments: [
        (RecorderError.noAudio, RecordingReply.nothingToSave),
        (.invalidState(.idle), .nothingRecording),
        (.superseded, .busy(.cancelling)),
    ])
    func losingARaceIsAnAnswerAndNeverSaved(_ error: RecorderError, _ reply: RecordingReply) async throws {
        let app = ActionsDouble(.recording)
        await app.set(stop: .failure(error))
        #expect(try await RecordingCommands(app).stop() == reply)
        #expect(reply.savedDuration == nil)
    }
}

@Suite struct PauseResumeMarkTests {
    @Test(arguments: [
        (RecorderPhase.idle, RecordingReply.nothingRecording, [String]()),
        (.starting, .busy(.starting), []),
        (.recording, .paused, ["pause"]),
        (.paused, .alreadyPaused, []),
        (.interrupted, .paused, ["pause"]),
        (.stopping, .busy(.stopping), []),
        (.cancelling, .busy(.cancelling), []),
    ])
    func pause(_ phase: RecorderPhase, _ reply: RecordingReply, _ calls: [String]) async throws {
        let app = ActionsDouble(phase)
        #expect(try await RecordingCommands(app).pause() == reply)
        #expect(await app.calls == calls)
    }

    @Test(arguments: [
        (RecorderPhase.idle, RecordingReply.nothingRecording, [String]()),
        (.starting, .busy(.starting), []),
        (.recording, .alreadyOpen(.recording), []),
        (.paused, .resumed, ["resume"]),
        (.interrupted, .resumed, ["resume"]),
        (.stopping, .busy(.stopping), []),
        (.cancelling, .busy(.cancelling), []),
    ])
    func resumeInTheBackground(_ phase: RecorderPhase, _ reply: RecordingReply, _ calls: [String]) async throws {
        let app = ActionsDouble(phase)
        #expect(try await RecordingCommands(app).resume { await app.note("open") } == reply)
        #expect(await app.calls == calls)
    }

    /// The recorder answers when the microphone is open, before any audio has come.
    @Test(arguments: [RecorderPhase.paused, .interrupted, .recording])
    func withoutAudioNothingIsCalledRecording(_ phase: RecorderPhase) async throws {
        let app = ActionsDouble(phase)
        await app.set(hasAudio: false)
        #expect(try await RecordingCommands(app, audioLimit: .milliseconds(20)).resume {} == .startedWithoutAudio)
        #expect(await RecordingCommands(app, audioLimit: .milliseconds(20)).start(audioOnly: nil) == .startedWithoutAudio)
    }

    @Test func theFirstAudioIsWaitedFor() async throws {
        let app = ActionsDouble(.paused)
        await app.set(hasAudio: false)
        async let reply = RecordingCommands(app, audioLimit: .seconds(20)).resume {}
        try await Task.sleep(for: .milliseconds(150))
        await app.set(hasAudio: true)
        #expect(try await reply == .resumed)
    }

    @Test func resumeOpensTheAppWhenTheMicrophoneIsRefusedInTheBackground() async throws {
        let app = ActionsDouble(.paused)
        await app.set(resume: [.startFailed("background")])
        #expect(try await RecordingCommands(app).resume { await app.note("open") } == .resumed)
        #expect(await app.calls == ["resume", "open", "resume"])
    }

    @Test func resumeDoesNotAskTwiceWhenOpeningTheAppAlreadyResumed() async throws {
        let app = ActionsDouble(.interrupted)
        await app.set(resume: [.startFailed("background")])
        #expect(try await RecordingCommands(app).resume { await app.set(phase: .recording) } == .resumed)
        #expect(await app.calls == ["resume"])
    }

    @Test func aResumeThatFailsInTheForegroundTooIsAnError() async {
        let app = ActionsDouble(.paused)
        await app.set(resume: [.startFailed("a"), .startFailed("b")])
        await #expect(throws: RecordingIntentError.notResumed) { try await RecordingCommands(app).resume {} }
    }

    @Test func aResumeWithoutPermissionSaysSoAndDoesNotOpenTheApp() async {
        let app = ActionsDouble(.paused)
        await app.set(resume: [.microphoneDenied])
        await #expect(throws: RecordingIntentError.microphoneOff) {
            try await RecordingCommands(app).resume { await app.note("open") }
        }
        #expect(await app.calls == ["resume"])
    }

    @Test(arguments: [
        (RecorderPhase.idle, RecordingReply.nothingRecording),
        (.starting, .busy(.starting)),
        (.recording, .marked(12)),
        (.paused, .notMarkedWhile(.paused)),
        (.interrupted, .notMarkedWhile(.interrupted)),
        (.stopping, .busy(.stopping)),
        (.cancelling, .busy(.cancelling)),
    ])
    func mark(_ phase: RecorderPhase, _ reply: RecordingReply) async {
        let app = ActionsDouble(phase)
        #expect(await RecordingCommands(app).mark() == reply)
        #expect(await app.calls == ["mark"])
    }

    /// The reply is what the recorder did, not what it was doing a moment before.
    @Test func aPauseThatCameBeforeTheMarkIsSaid() async {
        let app = ActionsDouble(.recording)
        await app.set(mark: .notMarked(.paused))
        #expect(await RecordingCommands(app).mark() == .notMarkedWhile(.paused))
    }

    /// Nothing is being saved then, so it must not be said.
    @Test func aRecordingThatEndedWithoutAudioIsNotCalledBeingSaved() async {
        let app = ActionsDouble(.recording)
        await app.set(mark: .endedUnsaved)
        let reply = await RecordingCommands(app).mark()
        #expect(reply == .endedUnsaved)
        #expect(String(localized: reply.text).contains("nothing was saved"))
    }
}

/// The recording a command was for ends while the command waits, and another one may be open then.
/// Each answer says what is open, and none confirms the command for the other recording.
@Suite struct AnotherRecordingTests {
    static let answers: [(RecorderPhase, RecordingReply)] = [
        (.idle, .nothingRecording),
        (.starting, .busy(.starting)),
        (.recording, .alreadyOpen(.recording)),
        (.paused, .alreadyOpen(.paused)),
        (.interrupted, .alreadyOpen(.interrupted)),
        (.stopping, .busy(.stopping)),
    ]

    @Test(arguments: answers)
    func afterTheAppWasOpenedItIsNotResumed(_ phase: RecorderPhase, _ reply: RecordingReply) async throws {
        let app = ActionsDouble(.paused)
        await app.set(resume: [.startFailed("background")])
        #expect(try await RecordingCommands(app).resume { await app.replace(with: phase) } == reply)
        #expect(await app.calls == ["resume"])
    }

    @Test(arguments: answers)
    func itsAudioDoesNotConfirmAResume(_ phase: RecorderPhase, _ reply: RecordingReply) async throws {
        let app = ActionsDouble(.paused)
        await app.set(meanwhile: { $0.replace(with: phase) })
        #expect(try await RecordingCommands(app).resume {} == reply)
    }

    @Test func itsAudioDoesNotConfirmAResumeThatWaitsForAudio() async throws {
        let app = ActionsDouble(.paused)
        await app.set(hasAudio: false)
        async let reply = RecordingCommands(app, audioLimit: .seconds(20)).resume {}
        try await Task.sleep(for: .milliseconds(150))
        await app.replace(with: .recording)
        await app.set(hasAudio: true)
        #expect(try await reply == .alreadyOpen(.recording))
    }

    /// Without audio it is not called recording either.
    @Test func itHasToHaveAudioToo() async throws {
        let app = ActionsDouble(.paused)
        await app.set(hasAudio: false)
        await app.set(meanwhile: { $0.replace(with: .recording) })
        #expect(try await RecordingCommands(app, audioLimit: .milliseconds(20)).resume {} == .startedWithoutAudio)
    }

    /// Stop or Discard ended the recording while the microphone was opening.
    @Test(arguments: answers)
    func aResumeThatLostAgainstAStopSaysWhatIsOpen(_ phase: RecorderPhase, _ reply: RecordingReply) async throws {
        let app = ActionsDouble(.paused)
        await app.set(resume: [.superseded])
        await app.set(meanwhile: { $0.replace(with: phase) })
        #expect(try await RecordingCommands(app).resume {} == reply)
    }

    @Test(arguments: answers)
    func itIsNotCalledPaused(_ phase: RecorderPhase, _ reply: RecordingReply) async throws {
        let app = ActionsDouble(.recording)
        await app.set(meanwhile: { $0.replace(with: phase) })
        #expect(try await RecordingCommands(app).pause() == reply)
        #expect(await app.calls == ["pause"])
    }

    /// Writing the last audio of a pause can end the recording.
    @Test func aRecordingThatEndsWhileItIsPausedIsNotCalledPaused() async throws {
        let app = ActionsDouble(.recording)
        await app.set(meanwhile: { $0.set(phase: .stopping) })
        #expect(try await RecordingCommands(app).pause() == .busy(.stopping))
    }

    /// The user tapped Resume in the app while the microphone closed.
    @Test func aRecordingThatGoesOnIsNotCalledPaused() async throws {
        let app = ActionsDouble(.recording)
        await app.set(meanwhile: { $0.set(phase: .recording) })
        #expect(try await RecordingCommands(app).pause() == .alreadyOpen(.recording))
    }

    /// A start asks for no recording in particular: what it says is true of either one.
    @Test func aStartThatFoundARecordingSaysThatOneIsOpen() async throws {
        let app = ActionsDouble(.recording)
        await app.set(hasAudio: false)
        async let reply = RecordingCommands(app, audioLimit: .seconds(20)).start(audioOnly: nil)
        try await Task.sleep(for: .milliseconds(150))
        await app.replace(with: .recording)
        await app.set(hasAudio: true)
        #expect(await reply == .alreadyOpen(.recording))
    }
}

@Suite struct ToggleTests {
    @Test func idleOpensTheAppBeforeItAsksForAStart() async throws {
        let app = ActionsDouble(.idle)
        #expect(try await RecordingCommands(app).toggle { await app.note("open") } == .started)
        #expect(await app.calls == ["open", "requestStart setting"])
    }

    @Test func nothingStartsWhenTheAppCannotComeToTheForeground() async {
        let app = ActionsDouble(.idle)
        await #expect(throws: CannotOpen.self) { try await RecordingCommands(app).toggle { throw CannotOpen() } }
        #expect(await app.calls.isEmpty)
    }

    @Test(arguments: openPhases)
    func anOpenRecordingIsStoppedInTheBackground(_ phase: RecorderPhase) async throws {
        let app = ActionsDouble(phase)
        #expect(try await RecordingCommands(app).toggle { await app.note("open") } == .saved(65))
        #expect(await app.calls == ["stop"])
    }

    @Test(arguments: [RecorderPhase.starting, .stopping, .cancelling])
    func aSecondPressDoesNotUndoTheFirst(_ phase: RecorderPhase) async throws {
        let app = ActionsDouble(phase)
        #expect(try await RecordingCommands(app).toggle { await app.note("open") } == .busy(phase))
        #expect(await app.calls.isEmpty)
    }

    @Test func aRecordingThatOpensMeanwhileIsNotStartedAgain() async throws {
        let app = ActionsDouble(.idle)
        #expect(try await RecordingCommands(app).toggle { await app.set(phase: .recording) } == .alreadyOpen(.recording))
        #expect(await app.calls.isEmpty)
    }
}
