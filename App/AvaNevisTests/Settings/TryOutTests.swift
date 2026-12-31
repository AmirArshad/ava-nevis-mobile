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

    /// "Skip setup" on the page itself, and "Done" on the last one.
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
        if step == .summaries { flow.next(from: step) } else { flow.finish() }
        #expect(finished == 1 && bench.preferences.firstLaunchDone)
        // The same model goes on with it.
        #expect(bench.saved?.id == saved)
        #expect(bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .waiting(.needsModelSetup)))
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

@Suite @MainActor struct TryOutContentTests {
    @Test func aDownloadThatRunsNeedsNoButton() {
        for state in [TextState.waitingForDownload(.waitingForWiFi, bytes: 1), .downloading(language: "en", fraction: 0.3), .checkingDownload] {
            let content = TryOutContent(state)
            #expect(content.isPending && content.waitsForDownload && content.action == nil)
            // The row of the downloads says it.
            #expect(!content.showsLine)
        }
    }

    @Test func nothingIsPromisedWithoutConsent() {
        for state in [TextState.setUp(language: "en", bytes: 1, isUpdate: false), .chooseLanguage, .downloadFailed, .audioOnly, .notStarted] {
            let content = TryOutContent(state)
            #expect(!content.isPending && !content.waitsForDownload)
        }
        #expect(TryOutContent(.setUp(language: "en", bytes: 1, isUpdate: false)).action == .setUp)
        #expect(TryOutContent(.chooseLanguage).action == .chooseLanguage)
        #expect(TryOutContent(.unsupported(language: "zu")).action == .chooseAnotherLanguage)
        #expect(TryOutContent(.audioOnly).action == .transcribe)
    }

    @Test func workIsPendingAndItsEndIsNot() {
        for state in [TextState.waiting(.turn), .preparing, .transcribing(0.4)] {
            #expect(TryOutContent(state).isPending && TryOutContent(state).action == nil)
        }
        for state in [TextState.ready, .noSpeech, .failed] { #expect(!TryOutContent(state).isPending) }
        #expect(TryOutContent(.failed).action == .tryAgain)
        #expect(TryOutContent(.noSpeech).action == .recordAgain)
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
