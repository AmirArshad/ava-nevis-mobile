import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import Foundation
import Testing
import os
@testable import AvaNevis

@MainActor
@Suite struct RecordStartTests {
    @Test func theOrderIsReminderPermissionStart() async {
        let bench = RecordBench(permission: .undetermined, reminderSeen: false)
        await bench.follow()
        await bench.model.startTapped()
        #expect(bench.model.startStep == .reminder)
        #expect(!bench.preferences.recordingReminderSeen)
        #expect(bench.permission.asked == 0)

        await bench.model.acceptReminder()
        #expect(bench.preferences.recordingReminderSeen)
        #expect(bench.permission.asked == 1, "Continue is followed by the system's question, with no page between")
        #expect(bench.model.startStep == nil)
        #expect(await bench.recorder.calls == ["start"])
        #expect(bench.model.display.controls == .session)
    }

    @Test func theReminderComesOnce() async {
        let bench = RecordBench(reminderSeen: false)
        await bench.follow()
        await bench.model.startTapped()
        await bench.model.acceptReminder()
        await bench.model.stop()
        await bench.model.startTapped()
        #expect(bench.model.startStep == nil)
        #expect(await bench.recorder.calls == ["start", "stop", "start"])
    }

    @Test func closingTheReminderStartsNothingAndShowsItAgain() async {
        let bench = RecordBench(reminderSeen: false)
        await bench.follow()
        await bench.model.startTapped()
        bench.model.dismissStartSheet()
        #expect(!bench.preferences.recordingReminderSeen)
        #expect(await bench.recorder.calls.isEmpty)
        await bench.model.startTapped()
        #expect(bench.model.startStep == .reminder)
    }

    @Test func aRefusedMicrophoneStartsNothing() async {
        let bench = RecordBench(permission: .undetermined)
        await bench.follow()
        bench.permission.answer = false
        await bench.model.startTapped()
        #expect(bench.permission.asked == 1)
        #expect(bench.model.startStep == .denied, "also when the refusal comes just now")
        #expect(bench.model.display.line.text == "Microphone access is off")
        #expect(await bench.recorder.calls.isEmpty)
    }

    @Test func afterTheReminderRecordAsksTheSystemAtOnce() async {
        let bench = RecordBench(permission: .undetermined)
        await bench.follow()
        await bench.model.startTapped()
        #expect(bench.permission.asked == 1)
        #expect(bench.model.startStep == nil)
        #expect(await bench.recorder.calls == ["start"])
    }

    @Test func aDeniedMicrophoneIsNotAskedForAgain() async {
        let bench = RecordBench(permission: .denied)
        await bench.follow()
        await bench.model.startTapped()
        #expect(bench.model.startStep == .denied)
        #expect(bench.permission.asked == 0)
    }

    @Test func theDenialGoesAwayOnceTheMicrophoneIsAllowed() async {
        let bench = RecordBench(permission: .denied)
        await bench.follow()
        await bench.model.startTapped()
        await bench.model.activate()
        #expect(bench.model.startStep == .denied, "back from Settings without a change")
        bench.permission.permission = .granted
        await bench.model.activate()
        #expect(bench.model.startStep == nil)
        #expect(!bench.model.microphoneIsDenied)
        #expect(await bench.recorder.calls.isEmpty, "it does not start by itself")
        await bench.model.startTapped()
        #expect(await bench.recorder.calls == ["start"])
    }

    @Test func whileTheMicrophoneOpensItSaysStartingAndNotRecording() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.holdStart()
        let start = Task { await bench.model.startTapped() }
        #expect(await eventually { await bench.recorder.calls == ["start"] })
        #expect(bench.model.display.controls == .starting)
        #expect(bench.model.display.line.text == "Starting")
        await bench.model.startTapped()
        #expect(await bench.recorder.calls == ["start"], "a second tap does nothing")
        await bench.recorder.release()
        await start.value
        #expect(bench.model.display.waveform == .live)
    }

    @Test func aCancelledStartNeverRecords() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.holdStart()
        let start = Task { await bench.model.startTapped() }
        #expect(await eventually { await bench.recorder.status().phase == .starting })
        // Worst case: the microphone opens in spite of the cancel.
        await bench.recorder.fail(commands: .superseded)
        await bench.model.cancelStart()
        await bench.recorder.fail(commands: nil)
        await bench.recorder.release()
        await start.value
        #expect(await bench.recorder.status().phase == .idle)
        #expect(bench.model.notice == nil)
        #expect(await bench.queue.enqueued.isEmpty)
    }

    /// Cancel is there already while the waveform is made ready for the new recording.
    @Test func aStartCancelledBeforeTheRecorderIsAskedNeverAsksIt() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.holdRecentLevels()
        let start = Task { await bench.model.startTapped(audioOnly: true) }
        #expect(await eventually { await bench.recorder.isHolding })
        #expect(bench.model.display.controls == .starting)
        await bench.model.cancelStart()
        #expect(bench.model.display.controls == .start && !bench.model.isStarting)
        await bench.recorder.release()
        await start.value
        #expect(await bench.recorder.calls.isEmpty)
        #expect(bench.model.notice == nil)
        // What the cancelled start asked for is gone with it.
        await bench.model.startTapped()
        #expect(await bench.recorder.calls == ["start"])
        #expect(await bench.recorder.startOptions.last?.audioOnly == false)
        #expect(bench.model.display.controls == .session)
    }

    @Test func aSecondTapRightAfterTheCancelRecords() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.holdRecentLevels()
        let first = Task { await bench.model.startTapped(audioOnly: true) }
        #expect(await eventually { await bench.recorder.isHolding })
        await bench.model.cancelStart()
        // The cancelled one still waits.
        await bench.model.startTapped()
        #expect(await bench.recorder.calls == ["start"])
        await bench.recorder.release()
        await first.value
        #expect(await bench.recorder.calls == ["start"])
        #expect(await bench.recorder.startOptions.last?.audioOnly == false)
        #expect(bench.model.display.controls == .session)
    }

    @Test(arguments: [
        (RecorderError.storageFull, "Not enough storage to record"),
        (.startFailed("The microphone is busy."), "Recording did not start"),
        (.invalidState(.recording), "Recording did not start"),
    ])
    func aFailedStartIsReported(_ error: RecorderError, _ title: String) async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.fail(start: error)
        await bench.model.startTapped()
        #expect(bench.problem?.title == title)
        #expect(bench.model.display.controls == .start)
        #expect(bench.model.haptic.kind == .warning)
    }

    @Test func aDenialFoundByTheRecorderOpensTheSettingsSheet() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.fail(start: .microphoneDenied)
        await bench.model.startTapped()
        #expect(bench.model.startStep == .denied)
    }

    @Test func theChoicesAreFixedAtStart() async {
        let bench = RecordBench(engine: .parakeetV3)
        await bench.follow()
        await bench.model.startTapped()
        #expect(await bench.recorder.startOptions == [
            RecordingOptions(audioOnly: false, transcription: .init(engine: .parakeetV3)),
        ])
        await bench.model.stop()
        bench.preferences.recordAudioOnly = true
        await bench.model.startTapped()
        #expect(await bench.recorder.startOptions.last == RecordingOptions(audioOnly: true, transcription: .init(engine: .parakeetV3)))
    }

    /// Also when the system does not answer about its languages at all.
    @Test(.timeLimit(.minutes(1))) func aStartWaitsForNoAnswerAboutLanguages() async {
        let bench = RecordBench()
        bench.preferences.languages.add("ja")
        await bench.queue.fallSilent()
        await bench.model.startTapped()
        #expect(await bench.recorder.startOptions == [RecordingOptions(transcription: .init(engine: .unassigned, language: "ja"))])
        await bench.queue.speak()
    }

    @Test func thePlanSaysWhatHappensAfterStop() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.model.refreshPlan()
        #expect(bench.model.plan == .noLanguage)
        bench.preferences.keep(engine: .parakeetV3)
        await bench.model.refreshPlan()
        #expect(bench.model.plan == .transcribe)
        await bench.queue.set(.needsSetup)
        await bench.model.refreshPlan()
        #expect(bench.model.plan == .needsDownload)
        bench.preferences.recordAudioOnly = true
        await bench.model.refreshPlan()
        #expect(bench.model.plan == .audioOnly)
    }
}

@MainActor
@Suite struct RecordBackupNoteTests {
    @Test func theLineStandsOnlyWhileTheQuestionIsOpenAndNothingIsSaved() {
        #expect(BackupNote.isShown(questionSettled: false, hasNoRecordings: true))
        #expect(!BackupNote.isShown(questionSettled: true, hasNoRecordings: true))
        #expect(!BackupNote.isShown(questionSettled: false, hasNoRecordings: false))
    }

    @Test func aNewPersonReadsItBeforeTheFirstRecording() async {
        let bench = RecordBench()
        await bench.follow()
        #expect(bench.model.showsBackupNote)
        bench.preferences.backupQuestionSettled = true
        #expect(!bench.model.showsBackupNote)
    }
}

@MainActor
@Suite struct RecordSessionTests {
    @Test func stopSavesThenQueuesOnce() async {
        let bench = await RecordBench.recording(engine: .parakeetV3)
        await bench.model.stop()
        #expect(bench.saved?.duration == 65)
        #expect(bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .waiting(.queued)))
        #expect(await bench.queue.enqueued == [RecordingID("20261225_120000")])
        #expect(await bench.queue.origins == [.person])
        #expect(await bench.queue.requests == [TranscriptionRequest(engine: .parakeetV3)])

        bench.queue.updates.send(.init(recordingID: RecordingID("20261225_120000"), engine: .parakeetV3, state: .running(fraction: 0.2)))
        #expect(await eventually {
            bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .running(fraction: 0.2))
        })
    }

    @Test func aLanguageChosenFromTheNoticeGoesToTheSavedRecording() async {
        let bench = await RecordBench.recording()
        await bench.model.stop()
        #expect(bench.saved?.request == nil)
        let request = await bench.model.chooseSavedLanguage("en", of: RecordingID("20261225_120000"))
        #expect(request?.language == "en")
        #expect(bench.saved?.request == request)
    }

    /// Siri, a widget or another window: the page's own sheets give way at once.
    @Test func aStartFromOutsideIsBeginningWithItsFirstQuestion() async {
        let bench = RecordBench(reminderSeen: false)
        await bench.model.activate()
        #expect(!bench.model.isBeginning)
        #expect(await bench.model.startFromOutside(audioOnly: nil) == .waiting)
        #expect(bench.model.startStep == .reminder && bench.model.isBeginning)
        await bench.model.acceptReminder()
        #expect(bench.model.display.controls == .session && bench.model.isBeginning)
    }

    @Test func withoutAnEngineNothingIsQueued() async {
        let bench = await RecordBench.recording()
        await bench.model.stop()
        #expect(bench.saved?.transcription == .noEngine)
        #expect(await bench.queue.enqueued.isEmpty)
    }

    @Test func audioOnlyIsNeverQueuedAlsoWithAnEngine() async {
        let bench = await RecordBench.recording(engine: .parakeetV3, audioOnly: true)
        await bench.model.stop()
        #expect(bench.saved?.transcription == .audioOnly)
        #expect(await bench.queue.enqueued.isEmpty)
    }

    @Test func aRefusedQueueDoesNotHideThatTheRecordingIsSaved() async {
        let bench = await RecordBench.recording(engine: .parakeetV3)
        await bench.queue.fail(.engineFailed("No room."))
        await bench.model.stop()
        #expect(bench.saved?.transcription == .notQueued("No room."))
    }

    @Test func itSaysSavingUntilStopReturns() async {
        let bench = await RecordBench.recording()
        await bench.recorder.holdStop()
        let stop = Task { await bench.model.stop() }
        #expect(await eventually { await bench.recorder.calls.last == "stop" })
        #expect(bench.model.display.line.text == "Saving")
        #expect(bench.model.display.controls == .finishing)
        #expect(bench.model.notice == nil)
        // Nothing else gets through meanwhile.
        await bench.model.togglePause()
        await bench.model.discard()
        await bench.model.stop()
        #expect(await bench.recorder.calls == ["start", "stop"])
        await bench.recorder.release()
        await stop.value
        #expect(bench.saved != nil)
        #expect(bench.model.display.controls == .start)
    }

    @Test func aFailedSaveOffersRecoveryAndQueuesNothing() async {
        let bench = await RecordBench.recording(engine: .parakeetV3)
        await bench.recorder.answer(stop: .failure(.saveFailed("Disk.")))
        await bench.model.stop()
        #expect(bench.saved == nil)
        #expect(bench.problem?.title == "Recording not saved")
        #expect(bench.problem?.remedy == .recovery)
        #expect(await bench.queue.enqueued.isEmpty)
        #expect(bench.problem?.technical == nil, "nothing to unfold")
    }

    @Test func theErrorBehindAFailedSaveIsThereForWhoeverAsks() async throws {
        let bench = await RecordBench.recording()
        await bench.recorder.answer(stop: .failure(.saveFailed(FailureReason("Disk.", technical: "NSPOSIXErrorDomain 28"))))
        await bench.model.stop()
        let problem = try #require(bench.problem)
        #expect(problem.technical == "NSPOSIXErrorDomain 28" && !problem.detail.contains("NSPOSIX"))
        #expect(RecordNoticeContent(.problem(problem), device: "iPhone", canOpenHistory: true).technical == "NSPOSIXErrorDomain 28")

        bench.model.dismissNotice()
        bench.recorder.events.send(.endedEarlyUnsaved(CaptureSessionID(), .storageFull, technical: "NSCocoaErrorDomain 640"))
        #expect(await eventually { bench.problem?.technical == "NSCocoaErrorDomain 640" })
    }

    @Test func supersededIsNotAnErrorToShow() async {
        let bench = await RecordBench.recording()
        await bench.recorder.answer(stop: .failure(.superseded))
        await bench.model.stop()
        #expect(bench.model.notice == nil)
    }

    @Test func discardSavesNothingQueuesNothingAndShowsNothingToOpen() async {
        let bench = await RecordBench.recording(engine: .parakeetV3)
        await bench.model.discard()
        #expect(await bench.recorder.calls == ["start", "discard"])
        #expect(bench.model.notice == nil)
        #expect(await bench.queue.enqueued.isEmpty)
        #expect(bench.model.display.controls == .start)
    }

    @Test func aFailedDiscardSaysTheAudioIsStillThere() async {
        let bench = await RecordBench.recording()
        await bench.recorder.fail(commands: .saveFailed("Disk."))
        await bench.model.discard()
        #expect(bench.problem?.title == "Recording not discarded")
    }

    @Test func aDiscardThatRemovedTheAudioIsNotCalledFailed() async {
        let bench = await RecordBench.recording()
        await bench.recorder.fail(commands: .saveFailed(.onlyLibraryCopyStayed))
        await bench.model.discard()
        #expect(bench.problem?.title == "Recording discarded")
        #expect(bench.problem?.detail == "The temporary recording was removed, but not its copy in the library.")
    }

    @Test func pauseAndResume() async {
        let bench = await RecordBench.recording()
        await bench.model.togglePause()
        #expect(bench.model.display.waveform == .paused)
        await bench.model.togglePause()
        #expect(await bench.recorder.calls == ["start", "pause", "resume"])
        #expect(bench.model.display.waveform == .live)
    }

    @Test func aMomentIsConfirmedForAWhile() async {
        let bench = await RecordBench.recording()
        await bench.model.mark()
        #expect(bench.model.markedPosition == 12)
        #expect(bench.model.haptic.kind == .mark)
        #expect(await eventually { bench.model.markedPosition == nil })
    }

    @Test func aMarkFromAShortcutIsNotTakenForThisOne() async {
        let bench = await RecordBench.recording()
        await bench.recorder.isAlsoMarkedByAnother(at: 13)
        await bench.model.mark()
        #expect(bench.model.markedPosition == 12)
        #expect(bench.model.status.markers == [12, 13])
    }

    /// The recording was paused elsewhere, and the page does not know it yet.
    @Test func whileItIsPausedNothingIsMarked() async {
        let bench = await RecordBench.recording()
        var paused = await bench.recorder.status()
        paused.phase = .paused
        await bench.recorder.become(paused)
        #expect(bench.model.display.waveform == .live)
        await bench.model.mark()
        #expect(bench.model.markedPosition == nil)
        #expect(await bench.recorder.status().markers.isEmpty)
    }

    @Test func aMomentIsNotConfirmedInTheNextRecording() async {
        let bench = await RecordBench.recording()
        await bench.recorder.become(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true), afterMark: true)
        await bench.model.mark()
        #expect(bench.model.markedPosition == nil)
        #expect(bench.model.status.markers.isEmpty)
    }

    @Test func aSecondTapWhileAMomentIsBeingMarkedDoesNothing() async {
        let bench = await RecordBench.recording()
        let before = bench.model.haptic.count
        let first = Task { await bench.model.mark() }
        let second = Task { await bench.model.mark() }
        await first.value
        await second.value
        #expect(await bench.recorder.calls == ["start", "mark"])
        #expect(bench.model.haptic.count == before + 1)
        await bench.model.mark()
        #expect(await bench.recorder.calls == ["start", "mark", "mark"], "the next moment can be marked")
    }

    @Test func storageThatFallsBehindIsSaidAndFelt() async {
        let bench = await RecordBench.recording()
        let before = bench.model.haptic.count
        var status = await bench.recorder.status()
        status.warnings = [.storageSlow]
        await bench.recorder.set(status)
        #expect(await eventually(within: .seconds(2)) { bench.spoken.texts.contains { $0.contains("Some audio may be lost") } })
        #expect(bench.model.haptic == .init(kind: .warning, count: before + 1))
        // Once, not with every status.
        status.capturedDuration += 1
        await bench.recorder.set(status)
        #expect(await eventually { bench.model.status.capturedDuration == status.capturedDuration })
        #expect(bench.model.haptic.count == before + 1)
    }

    @Test func aMomentThatWasNotKeptIsNotConfirmed() async {
        let bench = await RecordBench.recording()
        await bench.recorder.losesMarkers()
        await bench.model.mark()
        #expect(bench.model.markedPosition == nil)
        #expect(bench.model.haptic.kind != .mark)
    }

    @Test func levelsDrawTheWaveformAndOldBarsGoWhenAudioStops() async {
        let bench = await RecordBench.recording()
        let screen = await bench.showLevels()
        bench.recorder.levels.send(AudioLevel(peak: 0.5, rms: 0.2))
        #expect(await eventually { bench.model.waveform[0] == 0.5 })
        var status = await bench.recorder.status()
        status.audioArriving = false
        status.warnings = [.noAudioArriving]
        await bench.recorder.set(status)
        #expect(await eventually { bench.model.display.waveform == .noAudio })
        #expect(bench.model.waveform[0] == 0)
        #expect(bench.spoken.texts.contains { $0.hasPrefix("No audio arriving") })
        #expect(bench.model.haptic.kind == .warning)
        await screen.leave()
    }

    @Test func aNewModelPicksUpARunningSession() async {
        let bench = await RecordBench.recording()
        let other = RecordBench(recorder: bench.recorder)
        await other.model.activate()
        #expect(other.model.display.waveform == .live)
        await other.model.stop()
        #expect(other.saved != nil)
    }
}

@MainActor
@Suite struct RecordEventTests {
    private let ended = StoppedRecording(recordingID: RecordingID("20261225_130000"), duration: 30, endReason: .inputLost)

    @Test func anInterruptionIsAnnouncedAndItsGapShown() async {
        let bench = await RecordBench.recording()
        var status = await bench.recorder.status()
        status.phase = .interrupted
        status.audioArriving = false
        await bench.recorder.set(status)
        bench.recorder.events.send(.interrupted)
        #expect(await eventually { bench.spoken.texts.contains { $0.hasPrefix("Recording interrupted") } })
        #expect(await eventually { bench.model.display.waveform == .interrupted })
        #expect(bench.model.lastGap == nil)

        status.phase = .recording
        status.audioArriving = true
        status.gaps = [CaptureGap(position: 10, duration: 42, reason: .interruption)]
        await bench.recorder.set(status)
        bench.recorder.events.send(.resumedAfterInterruption(gap: 42))
        #expect(await eventually { bench.model.lastGap?.duration == 42 })
        #expect(await eventually { bench.spoken.texts.contains { $0.hasPrefix("Recording continues") } })
    }

    @Test func aRecordingThatEndedByItselfIsShownAsSaved() async {
        let bench = await RecordBench.recording()
        await bench.recorder.set(.idle)
        bench.recorder.events.send(.endedEarly(ended))
        #expect(await eventually { bench.saved?.endReason == .inputLost })
        #expect(await eventually { await bench.queue.origins == [.automatic] })
    }

    @Test func anEarlyEndThatWasNotSavedSaysWhetherItCanBeRecovered() async {
        let bench = await RecordBench.recording()
        let id = CaptureSessionID()
        bench.recorder.events.send(.endedEarlyUnsaved(id, .storageFull))
        #expect(await eventually { bench.problem != nil })
        #expect(bench.problem?.title == "Recording ended early and was not saved")
        #expect(bench.problem?.remedy == RecordNotice.Problem.Remedy.none)

        bench.model.dismissNotice()
        await bench.recorder.leave([.init(id: id, startedAt: .now, recoverableDuration: 5, audioOnly: false)])
        bench.recorder.events.send(.endedEarlyUnsaved(id, .storageFull))
        #expect(await eventually { bench.problem?.remedy == .recovery })
    }

    @Test func anEarlyEndIsNotCalledEmptyWhenTheStorageCannotBeRead() async {
        let bench = await RecordBench.recording()
        await bench.recorder.set(canList: false)
        bench.recorder.events.send(.endedEarlyUnsaved(CaptureSessionID(), .storageFull))
        #expect(await eventually { bench.problem != nil })
        #expect(bench.problem?.detail.contains("No recoverable audio") == false)
    }

    /// What could not be looked at is not gone.
    @Test(arguments: [KeptCapture.Condition.libraryUnavailable, .unreadable, .noAudioFound])
    func anEarlyEndThatCannotBeCheckedIsNotCalledEmpty(_ condition: KeptCapture.Condition) async {
        let bench = await RecordBench.recording()
        let id = CaptureSessionID()
        await bench.recorder.leave([KeptCapture(id: id, condition: condition, location: "x")])
        bench.recorder.events.send(.endedEarlyUnsaved(id, .storageFull))
        #expect(await eventually { bench.problem != nil })
        #expect(bench.problem?.detail.contains("No recoverable audio") == (condition == .noAudioFound))
        #expect(bench.problem?.remedy == RecordNotice.Problem.Remedy.none)

        let sent = Mailbox()
        let alerts = RecordingAlerts(services: bench.services, notifier: RecordingNotifier { await sent.add($0) }, isAppActive: { false })
        await alerts.handle(.endedEarlyUnsaved(id, .storageFull))
        #expect(await sent.alerts.first?.body.contains("No recoverable audio") == (condition == .noAudioFound))
    }

    @Test(arguments: [true, false])
    func notificationsComeOnlyWhileTheAppIsNotActive(_ isActive: Bool) async {
        let sent = Mailbox()
        let bench = RecordBench()
        let alerts = RecordingAlerts(
            services: bench.services,
            notifier: RecordingNotifier { await sent.add($0) }, isAppActive: { isActive }
        )
        alerts.start()
        #expect(await eventually { await bench.recorder.eventStreams == 1 })
        bench.recorder.events.send(.interrupted)
        if !isActive {
            #expect(await eventually { await sent.alerts.map(\.title) == ["Recording interrupted"] })
        }
        // `handle` returns when everything is done, so an empty list is final.
        await alerts.handle(.interrupted)
        #expect(await sent.alerts.count == (isActive ? 0 : 2))
    }

    @MainActor private final class AppOnScreen { var isActive = false }

    /// What happens to the one notification, in order: a title when it is posted, "withdrawn"
    /// when it is taken back.
    private func followed(_ bench: RecordBench, isActive: @escaping @MainActor () -> Bool = { false }) -> (RecordingAlerts, OSAllocatedUnfairLock<[String]>) {
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let notifier = RecordingNotifier(post: { alert in
            // Slow, as the system can be: what comes next may not overtake it.
            for _ in 0..<20 { await Task.yield() }
            log.withLock { $0.append(alert.title) }
        }, withdraw: { log.withLock { $0.append("withdrawn") } })
        return (RecordingAlerts(services: bench.services, notifier: notifier, isAppActive: isActive), log)
    }

    /// "It resumes when the microphone is free" is not true after the user's pause.
    @Test func aPauseTakesBackTheNotificationOfItsOwnInterruptionOnly() async {
        let bench = RecordBench()
        let (alerts, log) = followed(bench)
        alerts.start()
        #expect(await eventually { await bench.recorder.eventStreams == 1 })
        for event in [RecorderEvent.interrupted, .interruptionEndedByPause, .interrupted] { bench.recorder.events.send(event) }
        let expected = ["Recording interrupted", "withdrawn", "Recording interrupted"]
        #expect(await eventually { log.withLock { $0.count } == expected.count })
        #expect(log.withLock { $0 } == expected)
    }

    enum EndByUser: CaseIterable, Sendable { case stop, discard }

    /// Stop from the Lock Screen or in the app: nothing is interrupted any more. With the real
    /// recorder, which has to say so.
    @Test(arguments: EndByUser.allCases)
    func stopAndDiscardTakeTheNotificationOfAnInterruptionBack(_ end: EndByUser) async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let library = FileRecordingLibrary(directories: directories)
        let source = SyntheticAudioSource()
        let recorder = CaptureRecorder(
            directories: directories, encoders: OpusFileEncoderFactory(), library: library, makeSource: { source }
        )
        let bench = RecordBench(recorder: recorder, directories: directories, library: library)
        let (alerts, log) = followed(bench)
        alerts.start()
        _ = try await recorder.start(RecordingOptions())
        source.deliver(seconds: 1)
        // The follower may not listen yet, and an event sent then is lost.
        #expect(await eventually { await recorder.status().capturedDuration >= 1 })
        source.send(.interruptionBegan)
        #expect(await eventually { log.withLock { $0 } == ["Recording interrupted"] })
        if end == .stop { _ = try await recorder.stop() } else { try await recorder.discard() }
        #expect(await eventually { log.withLock { $0 } == ["Recording interrupted", "withdrawn"] })
    }

    /// The app is on screen again, so nothing is posted, but what is there is no longer true.
    @Test(arguments: [RecorderEvent.interruptionEndedByPause, .resumedAfterInterruption(gap: 3), .endedEarlyUnsaved(CaptureSessionID(), .inputLost)])
    func whatEndsAnInterruptionInTheOpenAppTakesItsNotificationBack(_ event: RecorderEvent) async {
        let app = AppOnScreen()
        let (alerts, log) = followed(RecordBench(), isActive: { app.isActive })
        await alerts.handle(.interrupted)
        app.isActive = true
        await alerts.handle(event)
        #expect(log.withLock { $0 } == ["Recording interrupted", "withdrawn"])
        await alerts.handle(event)
        #expect(log.withLock { $0.count } == 2, "once")
    }

    @Test func thatARecordingEndedEarlyIsNeverTakenBack() async {
        let app = AppOnScreen()
        let (alerts, log) = followed(RecordBench(), isActive: { app.isActive })
        await alerts.handle(.interrupted)
        await alerts.handle(.endedEarlyUnsaved(CaptureSessionID(), .storageFull))
        // The next recording, with the app open: its interruption was not posted.
        app.isActive = true
        for event in [RecorderEvent.interrupted, .interruptionEndedByPause, .interrupted, .resumedAfterInterruption(gap: 3)] {
            await alerts.handle(event)
        }
        #expect(log.withLock { $0 } == ["Recording interrupted", "Recording ended early and was not saved"])
    }

    @Test(arguments: [true, false])
    func aNotificationNeverNamesTheRecording(_ isLocked: Bool) async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (library, id) = try await savedRecording(in: directories, request: .init(engine: .parakeetV3))
        try await library.rename(id, to: "Salary talk")
        let bench = RecordBench(directories: directories, library: library)
        bench.preferences.appLockEnabled = isLocked
        let sent = Mailbox()
        let alerts = RecordingAlerts(
            services: bench.services,
            notifier: RecordingNotifier { await sent.add($0) }, isAppActive: { false }
        )
        await alerts.handle(.endedEarly(.init(recordingID: id, duration: 1, endReason: .inputLost)))
        await alerts.handle(.endedEarlyUnsaved(CaptureSessionID(), .inputLost, technical: "Salary talk"))
        await alerts.handle(.interrupted)
        await alerts.handle(.resumedAfterInterruption(gap: 3))
        let alerted = await sent.alerts
        #expect(alerted.first == .init(title: "Recording ended early and was saved", body: "The microphone was lost and could not be reopened."))
        #expect(alerted.count == 4 && !alerted.contains { ($0.title + $0.body).contains("Salary") })
        #expect(await bench.queue.enqueued == [id], "with the engine saved in the recording, not today's choice")
        #expect(await bench.queue.origins == [.automatic], "nobody did anything")
    }
}

actor Mailbox {
    private(set) var alerts: [RecordingNotifier.Alert] = []
    func add(_ alert: RecordingNotifier.Alert) { alerts.append(alert) }
}
