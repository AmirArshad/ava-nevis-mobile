import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor @Suite struct ImportModelTests {
    private let sound = ImportProgress.converting(seconds: 50, total: 200)

    // MARK: The way through

    @Test func aFileGoesFromChoosingToSaved() async throws {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [sound], holdsRun: true))
        defer { bench.removeDefaults() }
        #expect(bench.model.display.showsSources && bench.model.display.canChoose)

        await bench.choose()
        #expect(bench.model.state.name == "Planning call")
        #expect(bench.model.state.candidate?.duration == 3_125)
        #expect(bench.system.opened == [ImportBench.file])
        #expect(bench.system.closed.isEmpty)

        bench.model.start()
        #expect(await eventually { bench.model.state.fraction == 0.25 })
        #expect(bench.model.display.status == .init(text: "Importing", indicator: .bar(0.25)))
        #expect(bench.system.closed.isEmpty)

        await bench.importer.report(.saving)
        #expect(await eventually { bench.model.state.stage == .importing(.saving) })
        #expect(bench.model.display.cancel == .roomOnly)
        await bench.importer.release()
        #expect(await eventually { bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .waiting(.queued)) })
        #expect(bench.model.state.stage == .idle)
        #expect(await bench.queue.enqueued == [ScriptedImporter.sampleRecording.recordingID])
        #expect(await bench.importer.runs == [RecordingOptions(transcription: TranscriptionRequest(engine: .parakeetV3))])
        await bench.expectEverythingGivenBack()
        // Each phase once.
        #expect(bench.spoken.texts == ["Checking the file", "Ready to import", "Importing", "Saving", "Import saved"])
    }

    @Test func theBannerFollowsTheJobAndGoesWithTheNextFile() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        await bench.choose()
        bench.model.start()
        #expect(await eventually { bench.saved?.transcription != nil })
        let id = ScriptedImporter.sampleRecording.recordingID
        #expect(await eventually {
            bench.queue.updates.send(.init(recordingID: id, engine: .parakeetV3, state: .running(fraction: 0.2)))
            return bench.saved?.transcription == .queued(engine: "Parakeet v3", state: .running(fraction: 0.2))
        })
        // It completes without a word.
        let run = EngineRun(engine: .parakeetV3, engineLabel: "Parakeet v3", model: "m", requestedCompute: "all",
                            deviceModel: "", osVersion: "", appVersion: "", completedAt: .now)
        await bench.library.set(Transcript(segments: [], language: nil, duration: 1, engineRun: run), for: id)
        await bench.queue.set(.completed)
        bench.queue.updates.send(.init(recordingID: id, engine: .parakeetV3, state: .completed))
        #expect(await eventually { bench.saved?.transcription == .noSpeech })

        await bench.choose()
        #expect(bench.model.result == nil)
        bench.model.cancel()
        #expect(bench.model.result == nil)
    }

    @Test func aFileThatHasToBeFetchedSaysSo() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        bench.system.source.value = .iCloud
        bench.system.fetch.value = nil
        bench.model.choose(ImportBench.file, from: .files)
        #expect(await eventually { bench.model.display.status?.text == "Getting the file from iCloud" })
        #expect(await bench.importer.inspected.isEmpty)
        bench.model.cancel()
        await bench.expectEverythingGivenBack()
    }

    @Test func aVideoShowsHowFarTheTransferIs() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        bench.model.choose(.endless(reporting: 0.379))
        #expect(bench.model.display.status == .init(text: "Getting the video from Photos", indicator: .spinner))
        #expect(await eventually { bench.model.display.status?.indicator == .bar(0.37) })
        bench.model.cancel()
        #expect(bench.model.state.stage == .idle)
        await bench.expectEverythingGivenBack(opened: 0)
    }

    @Test func aVideoGoesTheSameWayAndItsCopyIsRemoved() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        await bench.chooseVideo()
        #expect(await bench.importer.inspected.map(\.lastPathComponent) == ["IMG_0042.MOV"])
        #expect(await bench.importer.removedInboxes.isEmpty)
        bench.model.start()
        #expect(await eventually { bench.saved != nil })
        await bench.expectEverythingGivenBack(opened: 0)
        #expect(await bench.importer.removedInboxes.count == 1)
    }

    // MARK: Cancel

    @Test func cancelWhileChecking() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), holdsInspect: true))
        defer { bench.removeDefaults() }
        bench.model.choose(ImportBench.file, from: .files)
        #expect(await eventually { await bench.importer.isHolding })
        bench.model.cancel()
        #expect(bench.model.state == ImportState())
        await bench.expectEverythingGivenBack()
        #expect(bench.model.result == nil)
        #expect(bench.model.state == ImportState())
    }

    @Test(arguments: [false, true]) func cancelAtTheDecision(isVideo: Bool) async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        if isVideo { await bench.chooseVideo() } else { await bench.choose() }
        bench.model.cancel()
        #expect(bench.model.state.stage == .idle)
        #expect(bench.spoken.texts.last == "Import cancelled")
        await bench.expectEverythingGivenBack(opened: isVideo ? 0 : 1)
        #expect(await bench.importer.runs.isEmpty)
    }

    @Test(arguments: [ImportProgress.converting(seconds: 1, total: 2), .waitingForRecording]) func cancelWhileImporting(_ step: ImportProgress) async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [step], holdsRun: true))
        defer { bench.removeDefaults() }
        await bench.chooseVideo()
        bench.model.start()
        #expect(await eventually { await bench.importer.isHolding })
        #expect(await eventually { bench.model.state.stage == .importing(step) })
        bench.model.cancel()
        #expect(bench.model.display.cancel == .disabled)
        #expect(await eventually { bench.model.state.stage == .idle })
        #expect(bench.model.result == nil)
        await bench.expectEverythingGivenBack(opened: 0)
        #expect(await bench.queue.enqueued.isEmpty)
    }

    /// The engine had begun to save before it heard of the cancel. The recording is there, so
    /// it is said and transcribed.
    @Test func aCancelThatComesTooLateStillHandsOver() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [sound], holdsRun: true))
        defer { bench.removeDefaults() }
        await bench.choose()
        bench.model.start()
        #expect(await eventually { await bench.importer.isHolding })
        await bench.importer.report(.saving)
        if bench.model.state.stage != .importing(.saving) { bench.model.cancel() }
        await bench.importer.release()
        #expect(await eventually { bench.saved?.transcription != nil })
        #expect(await bench.queue.enqueued.count == 1)
        await bench.expectEverythingGivenBack()
    }

    @Test func savingCannotBeCancelled() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [.saving], holdsRun: true))
        defer { bench.removeDefaults() }
        await bench.choose()
        bench.model.start()
        #expect(await eventually { bench.model.state.stage == .importing(.saving) })
        bench.model.cancel()
        #expect(!bench.model.state.isCancelling)
        #expect(await eventually { await bench.importer.isHolding })
        await bench.importer.release()
        #expect(await eventually { bench.saved != nil })
    }

    @Test func anotherFileTakesThePlaceOfOneThatWaits() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        await bench.chooseVideo()
        let next = URL(filePath: "/tmp/Next.m4a")
        bench.model.choose(next, from: .files)
        #expect(await eventually { await bench.importer.inspected.last == next && bench.model.state.stage == .confirming })
        #expect(await bench.importer.removedInboxes.count == 1)
        #expect(bench.system.closed.isEmpty)
        bench.model.cancel()
        await bench.expectEverythingGivenBack()
    }

    // MARK: Errors

    @Test func aRefusedFileIsSaidAndGivenBack() async {
        let bench = ImportBench(ScriptedImporter(.failure(.noSound)))
        defer { bench.removeDefaults() }
        bench.model.choose(.copying)
        #expect(await eventually { bench.refusal == "This video has no audio." })
        #expect(bench.model.display.showsSources)
        await bench.expectEverythingGivenBack(opened: 0)
        #expect(bench.spoken.texts.last == "Not imported. This video has no audio.")
        bench.model.dismissResult()
        #expect(bench.model.result == nil)
    }

    @Test func anImportThatFailsIsSaidAndGivenBack() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), result: .failure(.saveFailed(reason: "No room."))))
        defer { bench.removeDefaults() }
        bench.model.isOnScreen = true
        await bench.choose()
        bench.model.start()
        #expect(await eventually { bench.refusal == "The audio could not be saved. No room." })
        await bench.expectEverythingGivenBack()
        #expect(await bench.queue.enqueued.isEmpty)
        // The screen moves the focus to it, which reads it.
        #expect(bench.spoken.texts.last == "Importing")
    }

    @Test func aFailedFetchNamesItsReason() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        bench.system.source.value = .iCloud
        bench.system.fetch.value = .failure(NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet),
        ]))
        bench.model.choose(ImportBench.file, from: .files)
        #expect(await eventually {
            bench.refusal == "Could not get the file from iCloud. There is no internet connection."
        })
        await bench.expectEverythingGivenBack()
        #expect(await bench.importer.inspected.isEmpty)
    }

    @Test func aVideoThatPhotosRefusesOnceIsAskedForAgain() async {
        let refused = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        for (error, failures, tries, works) in [
            (refused as any Error, 1, 2, true), (ImportError.notReadable, 1, 2, true), (refused, 9, 2, false),
            (offline, 9, 1, false), (ImportError.notEnoughSpace(needed: nil), 9, 1, false),
        ] {
            let bench = ImportBench(), asked = ImportSystem.Value(0)
            bench.model.choose(VideoTransfer { inbox, progress in
                asked.value += 1
                if asked.value <= failures { throw error }
                return try await VideoTransfer.copying.load(inbox, progress)
            })
            #expect(await eventually { works ? bench.model.state.stage == .confirming : bench.refusal != nil })
            #expect(asked.value == tries, "\(error)")
            bench.model.cancel()
            await bench.expectEverythingGivenBack(opened: 0)
            bench.removeDefaults()
        }
    }

    @Test func theLogHoldsCodesAndNoNames() {
        let inner = NSError(domain: NSPOSIXErrorDomain, code: 1, userInfo: [NSFilePathErrorKey: "/Planning call.mov"])
        let error = NSError(domain: NSCocoaErrorDomain, code: 257, userInfo: [
            NSLocalizedDescriptionKey: "Planning call.mov", NSUnderlyingErrorKey: inner,
        ])
        #expect(FailureCodes.text(error) == "NSCocoaErrorDomain 257 < NSPOSIXErrorDomain 1")
    }

    @Test func noRoomForTheCopyIsSaid() async {
        for (transfer, importer) in [
            (VideoTransfer { _, _ in throw ImportError.notEnoughSpace(needed: nil) }, ScriptedImporter(.success(ScriptedImporter.sample()))),
            (.copying, ScriptedImporter(.success(ScriptedImporter.sample()), inboxError: .notEnoughSpace(needed: nil))),
        ] {
            let bench = ImportBench(importer)
            bench.model.choose(transfer)
            #expect(await eventually { bench.refusal == "Not enough storage on this iPhone." })
            await bench.expectEverythingGivenBack(opened: 0)
            bench.removeDefaults()
        }
    }

    @Test func aFileThatNeedsNoAccessIsNotClosed() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        bench.system.needsAccess = false
        await bench.choose()
        bench.model.cancel()
        #expect(await eventually { bench.system.timesHeld == bench.system.timesGivenBack })
        #expect(bench.system.closed.isEmpty)
    }

    @Test func aFileThatDoesNotFitCannotBeStartedUntilThereIsRoom() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample(needed: 2_000, free: 1_000))))
        defer { bench.removeDefaults() }
        await bench.choose()
        #expect(bench.model.display.start?.isEnabled == false)
        bench.model.start()
        #expect(bench.model.state.stage == .confirming)
        await bench.importer.answer(inspect: .success(ScriptedImporter.sample(needed: 2_000, free: 3_000)))
        await bench.model.appBecameActive()
        #expect(bench.model.display.start?.isEnabled == true)
        #expect(bench.model.display.spaceNote == nil)
    }

    @Test func onlyAChangeOfTheChoiceLeavesTheFileAlone() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample(needed: 2_000, free: 1_000))))
        defer { bench.removeDefaults() }
        await bench.choose()
        #expect(await bench.importer.inspected.count == 1)

        bench.model.choice.choose(.language("fr"))
        await bench.model.replan()
        #expect(await bench.importer.inspected.count == 1)

        // The tab appears.
        await bench.model.refresh()
        #expect(await bench.importer.inspected.count == 2)
        await bench.model.appBecameActive()
        #expect(await bench.importer.inspected.count == 3)

        // A tap on the notification, for a file that was already being confirmed.
        let shared = ScriptedShelf.sample()
        bench.model.choose(shared)
        #expect(await eventually { bench.model.state.stage == .confirming })
        #expect(await bench.importer.inspected.count == 4)
        bench.model.openStraight(shared)
        #expect(await eventually { await bench.importer.inspected.count == 5 })
        #expect(bench.model.state.stage == .confirming)
        bench.model.cancel()
    }

    // MARK: Recordings go first

    @Test func nothingIsChosenOrStartedDuringARecording() async throws {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        await bench.follow()
        await bench.choose()
        await bench.record()
        #expect(bench.model.display.start?.isEnabled == false)
        #expect(bench.model.display.startNote?.text == "Finish recording before importing")
        bench.model.start()
        #expect(bench.model.state.stage == .confirming)
        #expect(await bench.importer.runs.isEmpty)
        bench.model.cancel()

        #expect(!bench.model.display.canChoose)
        #expect(bench.model.display.idleNote?.text == "Finish recording before importing")
        await bench.stopRecording()
        #expect(bench.model.display.canChoose)
        await bench.expectEverythingGivenBack()
    }

    @Test func aFileThatArrivesDuringARecordingIsRefusedAndItsCopyRemoved() async throws {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        await bench.follow()
        await bench.record()
        let inbox = try await bench.importer.makeInbox()
        bench.model.choose(inbox.appending(path: "a.mov"), from: .photos(inbox: inbox))
        #expect(bench.refusal == "A recording is in progress. Finish it, then choose the file again.")
        #expect(bench.model.state.stage == .idle)
        bench.model.choose(ImportBench.file, from: .files)
        bench.model.choose(.copying)
        await bench.expectEverythingGivenBack(opened: 0)
        #expect(await bench.importer.inboxes.count == 1)
        #expect(await bench.importer.inspected.isEmpty)
    }

    @Test func aFileThatArrivesDuringAnImportDisturbsNothing() async throws {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [sound], holdsRun: true))
        defer { bench.removeDefaults() }
        await bench.choose()
        bench.model.start()
        #expect(await eventually { bench.model.state.fraction == 0.25 })
        let before = bench.model.state
        let inbox = try await bench.importer.makeInbox()
        bench.model.choose(inbox.appending(path: "a.mov"), from: .photos(inbox: inbox))
        #expect(bench.refusal == "Another import is still running. Try again when it has finished.")
        #expect(bench.model.state == before)
        #expect(await eventually { await bench.importer.removedInboxes == [inbox] })
        #expect(bench.system.closed.isEmpty)

        bench.model.dismissResult()
        #expect(bench.model.result == nil)
        await bench.importer.release()
        #expect(await eventually { bench.saved != nil })
        await bench.expectEverythingGivenBack()
    }

    @Test func anImportWaitsForARecordingAndGoesOn() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [sound], holdsRun: true))
        defer { bench.removeDefaults() }
        await bench.follow()
        await bench.choose()
        bench.model.start()
        #expect(await eventually { bench.model.state.fraction == 0.25 })
        await bench.record()
        await bench.importer.report(.waitingForRecording)
        #expect(await eventually {
            bench.model.display.status == .init(text: "Waiting for the recording to finish", indicator: .waiting(0.25))
        })
        #expect(bench.model.display.cancel == .shown)
        await bench.stopRecording()
        await bench.importer.report(.converting(seconds: 100, total: 200))
        #expect(await eventually { bench.model.display.status?.indicator == .bar(0.5) })
        await bench.importer.release()
        #expect(await eventually { bench.saved != nil })
    }

    // MARK: Choices

    @Test func theChoiceForAFileNeverChangesSettings() async {
        let bench = ImportBench()
        defer { bench.removeDefaults() }
        bench.preferences.keep(engine: .parakeetV3, language: "de")
        let before = bench.preferences.languages
        await bench.choose()
        let choice = bench.model.choice
        #expect(choice.request == TranscriptionRequest(engine: .parakeetV3, language: "de"))
        choice.choose(.language("fr"))
        #expect(choice.request == TranscriptionRequest(engine: .parakeetV3, language: "fr"))
        choice.audioOnly = true
        bench.model.start()
        // Audio only keeps the language for later.
        let options = RecordingOptions(audioOnly: true, transcription: TranscriptionRequest(engine: .parakeetV3, language: "fr"))
        #expect(await eventually { await bench.importer.runs == [options] })
        #expect(bench.preferences.languages == before)
        #expect(!bench.preferences.recordAudioOnly)

        #expect(await eventually { bench.saved != nil })
        await bench.choose()
        #expect(bench.model.choice.request == TranscriptionRequest(engine: .parakeetV3, language: "de"))
        #expect(!bench.model.choice.audioOnly)
    }

    @Test func aLanguageChosenInSettingsMeanwhileCounts() async {
        let bench = ImportBench(engine: nil)
        defer { bench.removeDefaults() }
        await bench.choose()
        await bench.model.refresh()
        #expect(bench.model.display.start?.title == "Import")
        bench.preferences.languages.add("de")
        await bench.model.refresh()
        #expect(bench.model.display.start?.title == "Import and transcribe")
        // Until the file has a choice of its own.
        bench.model.choice.choose(.language("fr"))
        bench.preferences.languages.add("el")
        bench.preferences.languages.setUsual("el")
        #expect(bench.model.choice.pick == .language("fr"))
    }

    @Test func automaticIsNotKeptForLanguagesItCannotTellApart() {
        let bench = ImportBench(engine: nil)
        defer { bench.removeDefaults() }
        bench.preferences.systemLanguages = []
        bench.preferences.languages.add("de")
        let choice = ImportChoice(settings: bench.preferences)
        choice.choose(.automatic)
        #expect(choice.pick == .automatic)
        bench.preferences.languages.add("fa")
        #expect(choice.pick == .language("de"))
        #expect(LanguageChoices.picks(bench.preferences, selection: .automatic) == [.language("de"), .language("fa")])
        #expect(LanguageChoices.picks(bench.preferences, selection: .language("ja")).last == .language("ja"))
    }

    // MARK: Launch and the background

    @Test func whatALaunchFindsUnfinishedIsSaidUntilDismissed() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), leftovers: ["Interview"]))
        defer { bench.removeDefaults() }
        await bench.model.settleLeftovers()
        #expect(bench.model.result == .unfinished(["Interview"]))
        #expect(bench.model.display.canChoose)
        bench.model.dismissResult()
        #expect(bench.model.result == nil)
    }

    @Test func timeInTheBackgroundIsAskedForAgainOnReturn() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), holdsRun: true))
        defer { bench.removeDefaults() }
        await bench.choose()
        #expect(await eventually { bench.system.timesHeld == 1 && bench.system.timesGivenBack == 1 })
        bench.model.start()
        #expect(bench.system.timesHeld == 2)
        await bench.model.appBecameActive()
        #expect(bench.system.timesHeld == 3)
        #expect(bench.system.timesGivenBack == 2)
        bench.model.cancel()
        await bench.expectEverythingGivenBack()
        await bench.model.appBecameActive()
        #expect(bench.system.timesHeld == 3)
    }
}
