import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite @MainActor struct TryOutModelTests {
    private let saved = RecordingID("20261225_120000")

    private func page(_ bench: RecordBench, isFirstSetup: Bool = true) -> TryOutModel {
        TryOutModel(record: bench.model, preferences: bench.preferences, services: bench.services, isFirstSetup: isFirstSetup)
    }

    @Test func aTryOutIsItsOwnFromTheTapToTheResult() async {
        let bench = RecordBench(engine: .parakeetV3)
        let page = page(bench, isFirstSetup: false)
        await bench.model.activate()
        #expect(page.phase == .idle)
        await page.start()
        #expect(page.phase == .recording)
        #expect(bench.preferences.tryOutSession == bench.model.shownStatus.sessionID?.rawValue)
        #expect(bench.preferences.tryOutSession != nil && bench.preferences.tryOutRecording == nil)
        await bench.model.stop()
        // At once, before the link has looked into the library.
        #expect(page.phase == .saved(saved))
        page.follow()
        #expect(page.phase == .saved(saved))
    }

    @Test func aRecordingStartedElsewhereIsLeftAlone() async {
        let bench = RecordBench(engine: .parakeetV3)
        let page = page(bench, isFirstSetup: false)
        await bench.model.activate()
        await bench.model.startTapped()
        page.follow()
        #expect(page.phase == .elsewhere)
        #expect(bench.preferences.tryOutSession == nil)
        await bench.model.stop()
        page.follow()
        #expect(page.phase == .idle)
    }

    /// Both windows are idle, and the other one's start comes first.
    @Test func aStartThatAnotherWindowWonClaimsNothing() async {
        let bench = RecordBench(engine: .parakeetV3)
        let page = page(bench, isFirstSetup: false)
        await bench.model.activate()
        await bench.recorder.isTaken(by: CaptureSessionID())
        await page.start()
        #expect(bench.model.display.controls == .session && page.phase == .elsewhere)
        #expect(bench.preferences.tryOutSession == nil)
    }

    @Test func aRecoveredTryOutTakesItsWarningAlong() async {
        let bench = RecordBench(engine: .parakeetV3)
        await bench.recorder.answer(stop: .failure(.saveFailed(FailureReason("Full."))))
        let page = page(bench)
        await bench.model.activate()
        await page.start()
        let session = bench.model.startedSession
        await bench.model.stop()
        #expect(session != nil && bench.problem?.remedy == .recovery)
        await bench.model.recoveryClosed(unsaved: [session].compactMap(\.self))
        #expect(bench.problem != nil, "it is still not saved")
        await bench.model.recoveryClosed(unsaved: [])
        #expect(bench.problem == nil)
    }

    @Test func aLanguageIsTakenOnceAlsoWithoutANotice() async {
        let bench = RecordBench()
        // The page would ask again otherwise.
        #expect(await bench.model.chooseSavedLanguage("en", of: saved)?.language == "en")
        #expect(bench.model.notice == nil)
    }

    @Test func aTryOutThatWaitsForAnotherDownloadKeepsItsRow() {
        let state = TextState.downloading(language: "en", fraction: 0.3)
        let items = [TransferItem.speech(.parakeet, language: "en")]
        #expect(SetupTransfers.saysAll(about: state, of: .parakeet, in: items))
        #expect(!SetupTransfers.saysAll(about: state, of: .appleSpeech("ja"), in: items))
        #expect(!SetupTransfers.saysAll(about: state, of: .parakeet, in: []))
        #expect(!SetupTransfers.saysAll(about: .ready, of: .parakeet, in: items))
    }

    @Test func theFirstSetupShowsAnyOpenRecording() async {
        let bench = RecordBench(engine: .parakeetV3)
        let page = page(bench)
        await bench.model.activate()
        await bench.model.startTapped()
        page.follow()
        #expect(page.phase == .recording)
    }

    @Test func aClosedReminderClaimsNothing() async {
        let bench = RecordBench(reminderSeen: false, engine: .parakeetV3)
        let page = page(bench, isFirstSetup: false)
        await bench.model.activate()
        await page.start()
        #expect(bench.model.startStep == .reminder && page.phase == .idle)
        bench.model.dismissStartSheet()
        page.follow()
        // The next one is not the try-out.
        bench.preferences.recordingReminderSeen = true
        await bench.model.startTapped()
        page.follow()
        #expect(page.phase == .elsewhere && bench.preferences.tryOutSession == nil)
    }

    @Test func recordAgainKeepsTheEarlierOneUntilAnotherIsSaved() async {
        let bench = RecordBench(engine: .parakeetV3)
        bench.preferences.tryOutRecording = RecordingID("r1")
        let page = page(bench, isFirstSetup: false)
        await bench.model.activate()
        #expect(page.phase == .saved(RecordingID("r1")))
        page.recordAgain()
        #expect(page.phase == .idle && bench.preferences.tryOutRecording == RecordingID("r1"))
        await page.start()
        await bench.model.stop()
        page.follow()
        #expect(page.phase == .saved(saved))
    }

    @Test func anUnsavedTryOutShowsNoResult() async {
        let bench = RecordBench(engine: .parakeetV3)
        await bench.recorder.answer(stop: .failure(.noAudio))
        let page = page(bench)
        await bench.model.activate()
        await page.start()
        await bench.model.stop()
        page.follow()
        #expect(page.phase == .idle)
        #expect(bench.model.notice != nil)
        // It can still be recovered, and is the try-out then.
        #expect(bench.preferences.tryOutSession != nil)
    }

    /// "Skip recording" on the try-out page, "Done" on the last step, and legacy `.summaries` migration.
    @Test(arguments: [SetupStep.tryOut, .summaries]) func recordTellsAboutAWaitingTryOutAfterTheSetup(from step: SetupStep) async {
        let bench = RecordBench(engine: .parakeetV3)
        await bench.queue.set(.waiting(.needsModelSetup))
        let page = page(bench)
        await bench.model.activate()
        await page.start()
        await bench.model.stop()
        page.follow()
        bench.preferences.setupStep = step
        var finished = 0
        let flow = SetupFlow(preferences: bench.preferences) { finished += 1 }
        if step == .summaries { flow.migrateIfNeeded(hasOpenRecording: false) } else { flow.next(from: step) }
        #expect(finished == 1 && bench.preferences.firstLaunchDone)
        // The same model goes on with it.
        #expect(bench.saved?.id == saved)
        #expect(bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .waiting(.needsModelSetup)))
    }

    @Test func recordWithoutTranscriptionFlagOverridesOnlyThisTryOut() async {
        // A cancelled consent reminder preserves the override until a recording actually starts.
        let reminded = RecordBench(reminderSeen: false, engine: .parakeetV3, audioOnly: false)
        reminded.preferences.setupRecordWithoutTranscription = true
        let remindedPage = page(reminded, isFirstSetup: true)
        await reminded.model.activate()
        await remindedPage.start()
        #expect(reminded.model.startStep == .reminder && reminded.preferences.setupRecordWithoutTranscription)
        reminded.model.dismissStartSheet()
        remindedPage.follow()
        #expect(reminded.preferences.setupRecordWithoutTranscription)

        // Starting the try-out uses audio-only and consumes the one-recording override.
        reminded.preferences.recordingReminderSeen = true
        await remindedPage.start()
        #expect(!reminded.preferences.setupRecordWithoutTranscription, "consumed once recording starts")
        await reminded.model.stop()
        #expect(!reminded.preferences.recordAudioOnly, "global setting stays untouched")
        #expect(reminded.saved?.transcription == .audioOnly)

        // A second recording in the same onboarding flow does not inherit audio-only mode.
        remindedPage.recordAgain()
        await remindedPage.start()
        await reminded.model.stop()
        #expect(reminded.saved?.transcription != .audioOnly)

        // Outside first launch the flag is ignored so global recordAudioOnly applies normally.
        let standalone = RecordBench(engine: .parakeetV3, audioOnly: false)
        standalone.preferences.setupRecordWithoutTranscription = true
        let standalonePage = TryOutModel(
            record: standalone.model, preferences: standalone.preferences, services: standalone.services, isFirstSetup: false
        )
        await standalone.model.activate()
        await standalonePage.start()
        await standalone.model.stop()
        #expect(standalone.saved?.transcription != .audioOnly)
    }

    @Test func recordKnowsThatAnAudioOnlyTryOutIsTranscribedAfterAll() async {
        var recording = Recording(id: saved, title: "Try-out", date: .now, duration: 4)
        recording.audioOnly = true
        let library = LibraryDouble([recording])
        let bench = RecordBench(audioOnly: true, library: library)
        await bench.model.activate()
        await bench.model.startTapped()
        await bench.model.stop()
        #expect(bench.saved?.transcription == .audioOnly)
        recording.audioOnly = false
        recording.transcriptionRequest = TranscriptionRequest(engine: .parakeetV3)
        await library.set(items: [recording])
        await bench.model.followSaved(saved)
        #expect(bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .waiting(.queued)))
    }

    @Test func recordAgainIgnoresDelayedSettlementOfEarlierRecordingUntilNewSave() async {
        let first = RecordingID("r1")
        let second = RecordingID("r2")
        let bench = RecordBench(engine: .parakeetV3)
        bench.preferences.tryOutRecording = first
        let page = page(bench, isFirstSetup: false)
        await bench.model.activate()
        #expect(page.phase == .saved(first))

        // Clear tryOutRecording before simulating a delayed TryOutLink.settle() arriving after recordAgain().
        page.recordAgain()
        #expect(page.phase == .idle)
        bench.preferences.tryOutRecording = nil
        page.resultChanged()
        #expect(page.phase == .idle)

        // Repeat starting directly from fresh savedID before link.settle() writes tryOutRecording.
        await page.start()
        await bench.model.stop()
        page.follow()
        #expect(page.phase == .saved(saved))
        page.recordAgain()
        #expect(page.phase == .idle)

        // Delayed settle writes the dismissed recording ID — user must remain on .idle.
        bench.preferences.tryOutRecording = saved
        page.resultChanged()
        #expect(page.phase == .idle)

        // A genuinely different recording settling from elsewhere is shown.
        bench.preferences.tryOutRecording = second
        page.resultChanged()
        #expect(page.phase == .saved(second))
    }

    @Test func oneThatWasStoppedElsewhereIsFoundByTheLink() {
        let bench = RecordBench()
        let page = page(bench)
        page.recordAgain()
        bench.preferences.tryOutRecording = saved
        page.resultChanged()
        #expect(page.phase == .saved(saved))
        bench.preferences.tryOutRecording = nil
        page.resultChanged()
        #expect(page.phase == .idle)
    }
}

@Suite @MainActor struct TryOutBackupCopyTests {
    @Test func backupCopyMatchesEveryPreferenceState() {
        #expect(TryOutBackupCopy.text(choice: nil) == "Saved in Library. With iCloud Backup on, recordings are included by default.")
        #expect(TryOutBackupCopy.text(choice: true) == "Saved in Library. With iCloud Backup on, recordings are included.")
        #expect(TryOutBackupCopy.text(choice: false) == "Saved in Library. Recordings are excluded from device backups.")
    }
}

@Suite @MainActor struct TryOutImportOfferTests {
    @Test func importOfferShownDuringFirstLaunchIdleIncludingMicDeniedAndLowStorage() async {
        // Normal idle.
        let idle = RecordBench(engine: .parakeetV3)
        let idlePage = TryOutModel(record: idle.model, preferences: idle.preferences, services: idle.services, isFirstSetup: true)
        await idle.model.activate()
        #expect(idlePage.phase == .idle)
        #expect(TryOutImportOffer.isShown(isFirstSetup: true, phase: idlePage.phase))
        #expect(TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: idlePage.phase))

        // Microphone denied stays in .idle.
        let denied = RecordBench(permission: .denied, engine: .parakeetV3)
        let deniedPage = TryOutModel(record: denied.model, preferences: denied.preferences, services: denied.services, isFirstSetup: true)
        await denied.model.activate()
        #expect(denied.model.microphoneIsDenied && deniedPage.phase == .idle)
        #expect(TryOutImportOffer.isShown(isFirstSetup: true, phase: deniedPage.phase))
        #expect(TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: deniedPage.phase))

        // Low storage stays in .idle.
        let lowBench = RecordBench(engine: .parakeetV3)
        let lowModel = RecordModel(
            services: lowBench.services, preferences: lowBench.preferences,
            system: RecordEnvironment(
                microphonePermission: { .granted }, requestMicrophone: { true }, expectedInput: { nil },
                storage: { _ in StorageEstimate(freeBytes: 200_000_000, remainingRecordingTime: 0) },
                canAskForNotifications: { false }, requestNotifications: { false }
            )
        )
        let lowStoragePage = TryOutModel(
            record: lowModel, preferences: lowBench.preferences, services: lowBench.services, isFirstSetup: true
        )
        await lowModel.activate()
        #expect(lowStoragePage.isStorageLow && lowStoragePage.phase == .idle)
        #expect(TryOutImportOffer.isShown(isFirstSetup: true, phase: lowStoragePage.phase))
        #expect(TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: lowStoragePage.phase))
    }

    @Test func importOfferHiddenWhenRecordingElsewhereSavedOrStandalone() {
        #expect(!TryOutImportOffer.isShown(isFirstSetup: true, phase: .recording))
        #expect(TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: .recording))

        #expect(!TryOutImportOffer.isShown(isFirstSetup: true, phase: .elsewhere))
        #expect(!TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: .elsewhere))

        #expect(!TryOutImportOffer.isShown(isFirstSetup: true, phase: .saved(RecordingID("r1"))))
        #expect(!TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: .saved(RecordingID("r1"))))

        for phase in [TryOutModel.Phase.idle, .recording, .elsewhere, .saved(RecordingID("r1"))] {
            #expect(!TryOutImportOffer.isShown(isFirstSetup: false, phase: phase))
            #expect(!TryOutImportOffer.reservesSlot(isFirstSetup: false, phase: phase))
        }
    }
}

@Suite @MainActor struct TryOutGuidanceTests {
    @Test func downloadingWaitingAndVerifyingSpeechShowStationaryGuidanceAndDownloads() {
        let states: [TextState] = [
            .waitingForDownload(.waitingForWiFi, bytes: 632_169_729),
            .waitingForDownload(.waitingForConnection, bytes: 632_169_729),
            .downloading(language: "en", fraction: 0.42),
            .checkingDownload,
        ]
        for state in states {
            let guidance = TryOutGuidance(
                phase: .idle, isRecordingBlocked: false, isAudioOnly: false,
                speechState: state, device: "iPhone"
            )
            #expect(guidance == .downloadPending)
            #expect(guidance.text == "You can record now. Your text comes later.")
            #expect(guidance.showsDownloadsButton)
            #expect(guidance.text?.contains("%") == false)
        }
    }

    @Test func failedSpeechDownloadShowsStationaryFailureAndDownloads() {
        let guidance = TryOutGuidance(
            phase: .idle, isRecordingBlocked: false, isAudioOnly: false,
            speechState: .downloadFailed, device: "iPhone"
        )
        #expect(guidance == .downloadFailed)
        #expect(guidance.text == "You can record now. The transcription download failed.")
        #expect(guidance.showsDownloadsButton)
    }

    @Test func readyOrUnknownSpeechShowsNoGuidanceOrCelebration() {
        // Unrelated speaker or summary downloads leave speechState as .ready or nil.
        for state in [TextState?.some(.ready), nil, .checkingLanguage] {
            let guidance = TryOutGuidance(
                phase: .idle, isRecordingBlocked: false, isAudioOnly: false,
                speechState: state, device: "iPhone"
            )
            #expect(guidance == .none)
            #expect(guidance.text == nil)
            #expect(!guidance.showsDownloadsButton)
        }
    }

    @Test func audioOnlyOverridesSpeechDownloadWithNoDownloadsButton() {
        let guidance = TryOutGuidance(
            phase: .idle, isRecordingBlocked: false, isAudioOnly: true,
            speechState: .downloading(language: "en", fraction: 0.5), device: "iPhone"
        )
        #expect(guidance == .audioOnly)
        #expect(guidance.text == "Audio only. You can transcribe later in Library.")
        #expect(!guidance.showsDownloadsButton)
    }

    @Test func blockedRecordingSuppressesDownloadGuidance() {
        let blockedStates: [TextState] = [
            .downloading(language: "en", fraction: 0.3),
            .waitingForDownload(.waitingForWiFi, bytes: 100),
            .downloadFailed,
            .chooseLanguage,
            .setUp(language: "en", bytes: 632_169_729, isUpdate: false),
        ]
        for state in blockedStates {
            let guidance = TryOutGuidance(
                phase: .idle, isRecordingBlocked: true, isAudioOnly: false,
                speechState: state, device: "iPhone"
            )
            #expect(guidance == .none)
            #expect(guidance.text == nil)
        }
    }

    @Test func recordingAndSavedPhasesHideGuidance() {
        for phase in [TryOutModel.Phase.recording, .elsewhere, .saved(RecordingID("r1"))] {
            let guidance = TryOutGuidance(
                phase: phase, isRecordingBlocked: false, isAudioOnly: false,
                speechState: .downloading(language: "en", fraction: 0.2), device: "iPhone"
            )
            #expect(guidance == .none)
            #expect(guidance.text == nil)
        }
    }

    @Test func setupLanguageAndUnsupportedActionsStayQuietlyAvailable() {
        let choose = TryOutGuidance(
            phase: .idle, isRecordingBlocked: false, isAudioOnly: false,
            speechState: .chooseLanguage, device: "iPhone"
        )
        #expect(choose == .chooseLanguage)
        #expect(!choose.showsDownloadsButton)

        let setUpState = TextState.setUp(language: "en", bytes: 632_169_729, isUpdate: false)
        let setUp = TryOutGuidance(
            phase: .idle, isRecordingBlocked: false, isAudioOnly: false,
            speechState: setUpState, device: "iPhone"
        )
        #expect(setUp == .setUp(label: setUpState.line(device: "iPhone")))
        #expect(!setUp.showsDownloadsButton)

        let unsupportedState = TextState.unsupported(language: "zu")
        let unsupported = TryOutGuidance(
            phase: .idle, isRecordingBlocked: false, isAudioOnly: false,
            speechState: unsupportedState, device: "iPhone"
        )
        #expect(unsupported == .unsupported(label: unsupportedState.line(device: "iPhone")))
    }
}

@Suite @MainActor struct TryOutTransferTests {
    private let script = SettingsScript {
        $0.systemLanguages = ScriptedSpeech.languages
        var languages = LanguageSettings()
        languages.add("en-GB")
        $0.languages = languages
    }

    private func items(_ state: TextState?, isShowing: Bool = false) -> [TransferItem] {
        SetupTransfers.tryOutItems(for: nil, state: state, isShowing: isShowing, preferences: script.preferences)
    }

    @Test(arguments: [
        nil, TextState.waitingForDownload(.waitingForWiFi, bytes: nil), .downloading(language: "en", fraction: 0.2),
        .checkingDownload, .downloadFailed,
    ] as [TextState?])
    func aDownloadThatTheTextWaitsForIsFollowed(_ state: TextState?) {
        #expect(items(state) == [.speech(.parakeet, language: "en-GB")])
    }

    @Test(arguments: [
        TextState.audioOnly, .ready, .noSpeech, .failed, .transcribing(0.5), .waiting(.paused),
        .setUp(language: "en", bytes: 1, isUpdate: false),
    ])
    func nothingIsFollowedForATextThatWaitsForNoDownload(_ state: TextState) {
        #expect(items(state).isEmpty)
        // An open sheet goes on to say that it arrived.
        #expect(!items(state, isShowing: true).isEmpty)
    }
}

@Suite @MainActor struct TryOutContentTests {
    @Test func downloadPendingStatesShowCalmTextDownloadsAndNoPercentages() {
        let cases: [(TextState, String)] = [
            (.waitingForDownload(.waitingForWiFi, bytes: 632_169_729), "Waiting for Wi-Fi."),
            (.waitingForDownload(.waitingForConnection, bytes: 632_169_729), "Waiting for a connection."),
            (.downloading(language: "en", fraction: 0.37), "Waiting for the download."),
            (.checkingDownload, "Checking download."),
        ]
        for (state, expectedDetail) in cases {
            let content = TryOutContent(state, device: "iPhone")
            #expect(content.heading == "Transcript pending")
            #expect(content.detail == expectedDetail)
            #expect(content.detail?.contains("%") == false)
            #expect(content.action == .downloads)
            #expect(!content.showsLine)
            #expect(content.isPending)
            #expect(content.announcement == nil)
        }
    }

    @Test func queuedPreparingAndTranscribingStayCalmWithoutPercentages() {
        for state in [TextState.waiting(.turn), .preparing, .transcribing(0.42)] {
            let content = TryOutContent(state, device: "iPhone")
            #expect(content.heading == "Transcript pending")
            #expect(content.action == nil)
            #expect(!content.showsLine)
            #expect(content.isPending)
            #expect(content.detail?.contains("%") == false)
            #expect(content.announcement == nil)
        }
        #expect(TryOutContent(.transcribing(0.75), device: "iPhone").detail == "Transcribing")
        #expect(TryOutContent(.waiting(.leftApp), device: "iPhone").detail == TextState.waiting(.leftApp).line(device: "iPhone"))
    }

    @Test func pausedQueueStateDoesNotOfferNotifications() {
        #expect(TextState(job: .waiting(.appNotActive), wait: .paused, download: nil) == .waiting(.paused))
        let content = TryOutContent(.waiting(.paused), device: "iPhone")
        #expect(content.heading == "Transcript pending")
        #expect(content.detail == TextState.waiting(.paused).line(device: "iPhone"))
        #expect(!content.isPending)
        #expect(content.action == nil)
    }

    @Test func downloadFailedShowsErrorAndDownloadsActionWithoutNotificationOffer() {
        let content = TryOutContent(.downloadFailed, device: "iPhone")
        #expect(content.showsLine && content.isError)
        #expect(content.line == "Download failed")
        #expect(content.detail == "Try again in Downloads.")
        #expect(content.action == .downloads)
        #expect(!content.isPending)
        #expect(content.announcement == "Download failed")
    }

    @Test func audioOnlyHasNoSetupPromptNoTranscribeAndNoNotificationOffer() {
        let content = TryOutContent(.audioOnly, device: "iPhone")
        #expect(content.heading == "Audio only")
        #expect(content.detail == "You can transcribe later in Library.")
        #expect(content.action == nil)
        #expect(!content.needsSetup)
        #expect(!content.isPending)
        #expect(!content.showsLine)
        #expect(content.announcement == nil)
    }

    @Test func nothingIsPromisedWithoutConsent() {
        for state in [TextState.setUp(language: "en", bytes: 1, isUpdate: false), .chooseLanguage, .downloadFailed, .audioOnly, .notStarted, .unsupported(language: "zu")] {
            let content = TryOutContent(state, device: "iPhone")
            #expect(!content.isPending)
        }
        #expect(TryOutContent(.setUp(language: "en", bytes: 1, isUpdate: false), device: "iPhone").action == .setUp)
        #expect(TryOutContent(.chooseLanguage, device: "iPhone").action == .chooseLanguage)
        #expect(TryOutContent(.unsupported(language: "zu"), device: "iPhone").action == .chooseAnotherLanguage)
        #expect(TryOutContent(.notStarted, device: "iPhone").action == .transcribe)
    }

    @Test func terminalOutcomesAnnounceOnceAndExposeTheirAction() {
        let ready = TryOutContent(.ready, device: "iPhone")
        #expect(!ready.isPending && !ready.showsLine && ready.action == nil)
        #expect(ready.announcement == "Transcript ready")

        let failed = TryOutContent(.failed, device: "iPhone")
        #expect(!failed.isPending && failed.showsLine && failed.isError && failed.action == .tryAgain)
        #expect(failed.announcement == "Couldn’t transcribe")

        let noSpeech = TryOutContent(.noSpeech, device: "iPhone")
        #expect(!noSpeech.isPending && noSpeech.showsLine && !noSpeech.isError && noSpeech.action == .recordAgain)
        #expect(noSpeech.announcement == "No speech found")
    }
}

@Suite @MainActor struct TryOutTranscriptResolutionTests {
    private let segment = TranscriptSegment(start: 2.5, end: 5.0, text: "Hello there.")
    private func transcript(_ segments: [TranscriptSegment]) -> Transcript {
        Transcript(
            segments: segments, language: "en", duration: 5,
            engineRun: EngineRun(
                engine: .parakeetV3, engineLabel: "Parakeet v3", model: "test",
                deviceModel: "iPhone", osVersion: "26", appVersion: "1", completedAt: .now
            )
        )
    }

    @Test func loadingAndJobCompleteBeforeReloadStayPending() {
        #expect(
            TryOutTranscriptResolution(
                phase: .loading, state: nil, recordingTranscription: nil, transcript: nil, problem: nil
            ) == .loading
        )
        #expect(
            TryOutTranscriptResolution(
                phase: .ready, state: .ready, recordingTranscription: .pending, transcript: nil, problem: nil
            ) == .loading
        )
        #expect(
            TryOutTranscriptResolution(
                phase: .ready, state: .ready, recordingTranscription: nil, transcript: nil, problem: nil
            ) == .loading
        )
    }

    @Test func completedWithMissingTranscriptOrProblemIsUnreadable() {
        #expect(
            TryOutTranscriptResolution(
                phase: .ready, state: .ready, recordingTranscription: .completed, transcript: nil, problem: nil
            ) == .unreadable("The transcript file is missing.")
        )
        #expect(
            TryOutTranscriptResolution(
                phase: .ready, state: .ready, recordingTranscription: .completed, transcript: nil, problem: "Damaged file."
            ) == .unreadable("Damaged file.")
        )
    }

    @Test func completedWithEmptySegmentsIsNoSpeechAndWithSegmentIsReady() {
        #expect(
            TryOutTranscriptResolution(
                phase: .ready, state: .ready, recordingTranscription: .completed, transcript: transcript([]), problem: nil
            ) == .status(.noSpeech)
        )
        #expect(
            TryOutTranscriptResolution(
                phase: .ready, state: .ready, recordingTranscription: .completed, transcript: transcript([segment]), problem: nil
            ) == .ready(segment)
        )
    }

    @Test func reloadFailureHidesPendingAndStaleReadyTranscript() {
        // Pending -> reload failure
        #expect(
            TryOutTranscriptResolution(
                phase: .failed("Could not read recording."), state: .transcribing(0.5),
                recordingTranscription: .pending, transcript: nil, problem: nil
            ) == .loadFailed("Could not read recording.")
        )
        // Ready -> reload failure with stale transcript
        #expect(
            TryOutTranscriptResolution(
                phase: .failed("Could not read recording."), state: .ready,
                recordingTranscription: .completed, transcript: transcript([segment]), problem: nil
            ) == .loadFailed("Could not read recording.")
        )
    }
}

@Suite @MainActor struct TryOutAnnouncerTests {
    private let segment = TranscriptSegment(start: 0, end: 2, text: "First line.")

    @Test func initialObservationNeverAnnounces() {
        var ready = TryOutAnnouncer()
        #expect(ready.observe(.ready(segment), device: "iPhone") == nil)
        #expect(ready.observe(.ready(segment), device: "iPhone") == nil)

        var failed = TryOutAnnouncer()
        #expect(failed.observe(.status(.failed), device: "iPhone") == nil)
        #expect(failed.observe(.status(.failed), device: "iPhone") == nil)
    }

    @Test func retryThroughPendingStateAllowsSecondFailureAnnouncement() {
        var announcer = TryOutAnnouncer()
        #expect(announcer.observe(.status(.failed), device: "iPhone") == nil)
        #expect(announcer.observe(.status(.failed), device: "iPhone") == nil)

        let pendingStates: [TryOutTranscriptResolution] = [
            .loading,
            .status(.waitingForDownload(.waitingForWiFi, bytes: 100)),
            .status(.downloading(language: "en", fraction: 0.4)),
            .status(.checkingDownload),
            .status(.waiting(.turn)),
            .status(.preparing),
            .status(.transcribing(0.5)),
            .status(.checkingLanguage),
        ]
        for pending in pendingStates {
            #expect(announcer.observe(pending, device: "iPhone") == nil)
            #expect(announcer.observe(.status(.failed), device: "iPhone") == "Couldn’t transcribe")
            #expect(announcer.observe(.status(.failed), device: "iPhone") == nil)
        }
    }

    @Test func onlyTerminalOutcomesAnnounceAndDeduplicate() {
        var announcer = TryOutAnnouncer()
        #expect(announcer.observe(.loading, device: "iPhone") == nil)
        #expect(announcer.observe(.status(.downloadFailed), device: "iPhone") == "Download failed")
        #expect(announcer.observe(.status(.downloadFailed), device: "iPhone") == nil)
        #expect(announcer.observe(.status(.noSpeech), device: "iPhone") == "No speech found")
        #expect(announcer.observe(.status(.noSpeech), device: "iPhone") == nil)
        #expect(announcer.observe(.ready(segment), device: "iPhone") == "Transcript ready")
        #expect(announcer.observe(.ready(segment), device: "iPhone") == nil)
        #expect(announcer.observe(.unreadable("Missing."), device: "iPhone") == "Transcript could not be read")
        #expect(announcer.observe(.unreadable("Missing."), device: "iPhone") == nil)
        #expect(announcer.observe(.loading, device: "iPhone") == nil)
        #expect(announcer.observe(.unreadable("Missing."), device: "iPhone") == "Transcript could not be read")
        #expect(announcer.observe(.loadFailed("Boom"), device: "iPhone") == nil)
    }
}

@Suite @MainActor struct TryOutTranscriptDestinationTests {
    @Test func opensLibraryAtNonZeroStartForFirstLaunchAndStandalone() {
        let id = RecordingID("r42")
        let start: TimeInterval = 12.5
        #expect(
            TryOutTranscriptDestination.resolve(id: id, start: start, isFirstSetup: true)
                == .finishToLibrary(HistorySelection(id, at: start))
        )
        #expect(
            TryOutTranscriptDestination.resolve(id: id, start: start, isFirstSetup: false)
                == .openSheet(TryOutOpening(id: id, position: start))
        )
    }
}

@Suite @MainActor struct TextNoticeOfferTests {
    /// The system's switch.
    private final class Switch: @unchecked Sendable {
        var isUndecided: Bool
        var isAllowed: Bool
        var requests = 0
        init(isUndecided: Bool, isAllowed: Bool) { (self.isUndecided, self.isAllowed) = (isUndecided, isAllowed) }
    }

    private func offer(_ system: Switch) -> TextNoticeOffer {
        TextNoticeOffer(system: RecordEnvironment(
            microphonePermission: { .granted }, requestMicrophone: { true }, expectedInput: { nil }, storage: { _ in nil },
            canAskForNotifications: { system.isUndecided },
            requestNotifications: {
                system.requests += 1
                system.isUndecided = false
                return system.isAllowed
            }
        ))
    }

    @Test func onlyATapAsks() async {
        let system = Switch(isUndecided: true, isAllowed: true)
        let offer = offer(system)
        await offer.look()
        #expect(offer.state == .offer && system.requests == 0)
        await offer.ask()
        #expect(offer.state == .on && system.requests == 1)
    }

    @Test func whoAllowedItBeforeIsToldNothing() async {
        let offer = offer(Switch(isUndecided: false, isAllowed: true))
        await offer.look()
        #expect(offer.state == .none)
    }

    @Test func aRefusalPointsToTheSettingsAndIsLookedAtAgain() async {
        let system = Switch(isUndecided: true, isAllowed: false)
        let offer = offer(system)
        await offer.look()
        await offer.ask()
        #expect(offer.state == .off)
        system.isAllowed = true
        await offer.look()
        #expect(offer.state == .on)
    }
}
