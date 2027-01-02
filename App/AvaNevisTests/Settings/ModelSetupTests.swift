import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

@MainActor
private func makeModel(_ script: SettingsScript, isInUse: Bool = false) -> ModelSetupModel {
    ModelSetupModel(
        setup: script.models, details: script.models, storage: script.storage,
        preferences: script.preferences, deviceName: "iPhone", isInUse: { isInUse }
    )
}

/// What the bundled catalogue pins today.
private let total: Int64 = 632_169_729

@Suite @MainActor struct DownloadGateTests {
    private let facts = ModelFacts(
        name: "Model", purpose: "Purpose", downloadBytes: 100, source: "host/repo",
        revision: "abc", license: "licence", attribution: ""
    )
    private let details = ModelProgressDetails(
        stagedBytes: 0, totalBytes: 100, neededBytes: 300, installedRevision: nil
    )

    @Test func everyFactMustBeThere() {
        #expect(DownloadGate(facts: facts, details: details, freeBytes: 300) == .allowed)
        #expect(DownloadGate(facts: nil, details: details, freeBytes: 300) == .factsMissing)
        #expect(DownloadGate(facts: facts, details: nil, freeBytes: 300) == .factsMissing)
        for keyPath in [\ModelFacts.name, \.purpose, \.source, \.revision, \.license] {
            var incomplete = facts
            incomplete[keyPath: keyPath] = ""
            #expect(DownloadGate(facts: incomplete, details: details, freeBytes: 300) == .factsMissing)
        }
    }

    @Test(arguments: [nil, 0, -1] as [Int64?]) func aMissingSizeBlocks(bytes: Int64?) {
        var unknown = facts
        unknown.downloadBytes = bytes
        #expect(DownloadGate(facts: unknown, details: details, freeBytes: 300) == .factsMissing)
    }

    @Test func twoModelsKeepRoomForOtherDownloadsOnce() {
        func details(needed: Int64, reserved: Int64) -> ModelProgressDetails {
            ModelProgressDetails(stagedBytes: 0, totalBytes: 100, neededBytes: needed + reserved, reservedBytes: reserved)
        }
        func needed(_ own: ModelProgressDetails, _ other: ModelProgressDetails) -> Int64? {
            ModelSetupModel.sum(own, other, ownIsThere: false)?.neededBytes
        }
        #expect(needed(details(needed: 200, reserved: 0), details(needed: 50, reserved: 0)) == 250)
        // Speech is on its way.
        #expect(needed(details(needed: 200, reserved: 900), details(needed: 50, reserved: 900)) == 1_150)
        // The second model of the two is on its way as well.
        #expect(needed(details(needed: 200, reserved: 950), details(needed: 50, reserved: 900)) == 1_150)
    }

    @Test func tooLittleStorageBlocksAndUnknownStorageDoesNot() {
        #expect(DownloadGate(facts: facts, details: details, freeBytes: 299) == .notEnoughStorage(needed: 300, free: 299))
        #expect(DownloadGate(facts: facts, details: details, freeBytes: nil) == .allowed)
    }
}

/// The words of a consent card.
@Suite @MainActor struct ConsentWordsTests {
    private let size = ModelSetupPresentation.bytes(total)

    @Test func aCardIsHeadedByWhatItIsForAndNotByTheModel() async {
        #expect(ConsentWords.heading(languages: ["en-GB", "en-US"]) == "\(LanguageNames.name("en")) transcription")
        #expect(ConsentWords.heading(languages: []) == "Transcription")
        #expect(ConsentWords.heading(languages: ["de", "fr", "es", "it"]) == "Transcription")
        #expect(ConsentWords.purpose(languages: ["de"], device: "iPhone", isOneDownload: true)
            == "One-time download to turn \(LanguageNames.name("de")) speech into text on this iPhone.")
        #expect(ConsentWords.purpose(languages: ["de"], device: "iPad", isOneDownload: false)
            == "Turns \(LanguageNames.name("de")) speech into text on this iPad.", "the system's pack, and what is here already")

        let script = SettingsScript()
        script.preferences.languages.add("de")
        let speech = makeModel(script)
        #expect(speech.heading() == "\(LanguageNames.name("de")) transcription")
        // Where the page is about one language, the others stay out of it.
        #expect(speech.heading(languages: ["fr"]) == "\(LanguageNames.name("fr")) transcription")
        func model(_ id: ModelID) -> ModelSetupModel {
            ModelSetupModel(model: id, setup: script.models, details: script.models, storage: script.storage,
                            preferences: script.preferences, deviceName: "iPhone")
        }
        #expect(model(ModelCatalogue.speakersNemotron).heading() == "Find speakers")
        #expect(model(ModelCatalogue.summaryGemma).heading() == "Summaries")
        #expect(model(ModelCatalogue.summaryGemma).purpose() == "Makes summaries on this iPhone.")
    }

    @Test func theButtonSaysTheSizeAndWhenItWaitsForWiFi() async {
        #expect(ConsentWords.button("Download", bytes: total, waitsForWiFi: false) == "Download \(size)")
        #expect(ConsentWords.button("Download and use", bytes: total, waitsForWiFi: false) == "Download and use · \(size)")
        #expect(ConsentWords.button("Try again", bytes: total, waitsForWiFi: false) == "Try again · \(size)")
        #expect(ConsentWords.button("Download and use", bytes: total, waitsForWiFi: true) == "Download on Wi-Fi · \(size)")
        #expect(ConsentWords.button("Download", bytes: nil, waitsForWiFi: true) == "Download")

        let script = SettingsScript()
        let model = makeModel(script)
        await model.refresh()
        #expect(model.button(for: .download, isMetered: false) == "Download \(size)")
        #expect(model.button(for: .download, isMetered: true) == "Download on Wi-Fi · \(size)")
        await model.setMobileData(true)
        #expect(model.button(for: .download, isMetered: true) == "Download \(size)")
    }

    @Test func mobileDataSaysWhatTheSwitchMeans() {
        #expect(ConsentWords.mobileData(allowed: false, bytes: total) == "Waits for Wi-Fi.")
        #expect(ConsentWords.mobileData(allowed: true, bytes: total) == "Up to \(size) of mobile data.")
    }

    @Test func whatBlocksStandsInPlaceOfTheButton() {
        #expect(DownloadBlock(.allowed) == nil)
        let short = DownloadBlock(.notEnoughStorage(needed: 1_720_000_000, free: 900_000_000))
        #expect(short?.reason
            == "\(ModelSetupPresentation.bytes(1_720_000_000)) needed · \(ModelSetupPresentation.bytes(900_000_000)) available")
        #expect(short?.hint == "Free some space and try again.")
        #expect(short?.canCheckAgain == true)
        let missing = DownloadBlock(.factsMissing)
        #expect(missing?.reason == "This download can’t start because its details are missing.")
        #expect(missing?.canCheckAgain == false)
    }

    /// The model's name is in the details, also when a tap downloads two.
    @Test func thePairIsNamedInTheDetailsAndNotOnTheButton() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let model = ModelSetupModel(model: ModelCatalogue.speakersNemotron, services: script.services,
                                    dependencies: script.dependencies, preferences: script.preferences)
        await model.load()
        #expect(model.title(of: .download) == "Download and use")
        #expect(model.facts?.name == "Nemotron 3 and Community-1")
        await script.models.set(.ready, of: ModelCatalogue.speakers)
        await model.load()
        #expect(model.facts?.name != "Nemotron 3 and Community-1")
    }
}

@Suite @MainActor struct ModelSetupPresentationTests {
    private func details(staged: Int64 = 0) -> ModelProgressDetails {
        ModelProgressDetails(stagedBytes: staged, totalBytes: total, neededBytes: 1, installedRevision: nil)
    }

    private func show(_ state: ModelSetupState, staged: Int64 = 0) -> ModelSetupPresentation {
        ModelSetupPresentation(state: state, details: details(staged: staged), deviceName: "iPhone")
    }

    /// What deletes stands last and in red, and never between the user and Cancel or a download.
    @Test func whatDeletesIsKeptApartFromTheRest() {
        #expect(show(.ready).actions.filter(\.isMaintenance) == [.checkFiles, .remove])
        #expect(show(.notInstalled, staged: 5).actions.filter(\.isMaintenance) == [.deletePartial])
        #expect(show(.updateRequired).actions.filter(\.isMaintenance) == [.remove])
        #expect(show(.waiting(.waitingForWiFi)).actions.filter(\.isMaintenance).isEmpty)
        let failed = ModelSetupState.failed(code: ModelSetupPresentation.removeFailedCode, message: "")
        #expect(show(failed).actions.filter(\.isMaintenance) == [.tryRemovingAgain])
        for action in [ModelSetupPresentation.Action.remove, .deletePartial, .tryRemovingAgain] { #expect(action.isDestructive) }
        for action in [ModelSetupPresentation.Action.checkFiles, .cancel, .download, .continueDownload, .tryAgain, .update] {
            #expect(!action.isDestructive)
        }
    }

    @Test func everyStateOffersItsActions() {
        #expect(show(.notInstalled).actions == [.download])
        #expect(show(.notInstalled, staged: 5).actions == [.continueDownload, .deletePartial])
        #expect(show(.waiting(.waitingForWiFi)).actions == [.cancel])
        #expect(show(.waiting(.waitingForConnection)).actions == [.cancel])
        #expect(show(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)).actions == [.cancel])
        #expect(show(.verifying).actions.isEmpty)
        #expect(show(.preparing).actions.isEmpty)
        #expect(show(.ready).actions == [.checkFiles, .remove])
        #expect(show(.updateRequired).actions == [.update, .remove])
        #expect(show(.updateRequired, staged: 5).actions == [.continueDownload, .remove])
        #expect(show(.removing).actions.isEmpty)
        #expect(show(.failed(code: "MODEL_DOWNLOAD_FAILED", message: "x")).actions == [.tryAgain])
        #expect(show(.failed(code: "MODEL_DOWNLOAD_FAILED", message: "x"), staged: 5).actions == [.tryAgain, .deletePartial])
        #expect(show(.failed(code: "MODEL_REMOVE_FAILED", message: "x")).actions == [.tryRemovingAgain])
    }

    @Test func theRowNamesTheState() {
        #expect(show(.notInstalled).row == nil)
        for state: ModelSetupState in [
            .waiting(.waitingForWiFi), .downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5),
            .verifying, .preparing, .ready, .removing, .failed(code: "A", message: "b"),
        ] { #expect(show(state).row == state) }
    }

    /// Whatever starts a download stands under the facts.
    @Test func theFactsAreShownWithEveryDownloadButton() {
        for shown in [show(.notInstalled), show(.notInstalled, staged: 5), show(.updateRequired),
                      show(.failed(code: "A", message: "b"))] { #expect(shown.showsFacts) }
        for shown in [show(.ready), show(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)),
                      show(.failed(code: "MODEL_REMOVE_FAILED", message: "b"))] { #expect(!shown.showsFacts) }
    }

    @Test func partlyDownloadedSaysHowMuchIsHere() {
        let shown = show(.notInstalled, staged: 187_400_000)
        #expect(shown.title == "Partly downloaded")
        #expect(shown.notes.last == "Files downloaded so far are kept.")
        #expect(shown.notes.first == "\(ModelSetupPresentation.bytes(187_400_000)) of \(ModelSetupPresentation.bytes(total)) already on this iPhone.")
    }

    @Test func anOldSetIsSaidToBeUnusedAndKept() {
        let shown = show(.updateRequired)
        #expect(shown.title == "Update required")
        #expect(shown.row == nil && shown.problem == nil)
        #expect(shown.showsMobileData && shown.showsFacts)
        #expect(shown.notes.count == 2)
        #expect(shown.notes.first?.contains("Update to transcribe") == true)
        #expect(shown.notes.first?.contains("no longer used") == true)
        #expect(shown.notes.last == "Current files stay on this iPhone until the update is verified.")
        let partly = show(.updateRequired, staged: 187_400_000)
        #expect(partly.title == "Update required")
        #expect(partly.notes.contains("\(ModelSetupPresentation.bytes(187_400_000)) of \(ModelSetupPresentation.bytes(total)) update already on this iPhone."))
        #expect(!ModelSetupState.updateRequired.isBusy)
    }

    @Test func aRunningDownloadSaysBytesAndWhatStopsIt() {
        let notes = show(.downloading(receivedBytes: 1_000_000, totalBytes: total, fraction: 0)).notes
        #expect(notes.first == "\(ModelSetupPresentation.bytes(1_000_000)) of \(ModelSetupPresentation.bytes(total))")
        #expect(notes.contains { $0.contains("continues if you leave AvaNevis") })
    }

    @Test func theTwoWaitsAreWordedDifferently() {
        #expect(show(.waiting(.waitingForWiFi)).notes.first?.contains("mobile data") == true)
        #expect(show(.waiting(.waitingForConnection)).notes.first?.contains("is online") == true)
    }

    @Test func theFirstLoadIsAnnouncedAsSlow() {
        #expect(show(.preparing).notes.first?.contains("over a minute") == true)
    }
}

@Suite @MainActor struct ModelSetupFlowTests {
    @Test func lookingNeverStartsADownload() async {
        let script = SettingsScript(models: ScriptedModelStore(staged: 1000))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .notInstalled })
        #expect(model.presentation?.title == "Partly downloaded")
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func downloadStartsOnTapAndEndsReady() async {
        let script = SettingsScript()
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        await model.perform(.download)
        #expect(await eventually { model.state == .ready })
        #expect(await script.models.installCalls == 1)
        #expect(await script.models.mobileDataAllowed == false)
        watching.cancel()
    }

    @Test func aSecondTapBeforeTheFirstShowsStartsNothing() async {
        let script = SettingsScript()
        await script.models.setHoldsInstall(true)
        let model = makeModel(script)
        var starts = 0
        let first = Task { await model.perform(.download) { starts += 1 } }
        #expect(await eventually { await script.models.installCalls == 1 })
        await model.perform(.download) { starts += 1 }
        #expect(starts == 1)
        #expect(model.notice == nil)
        // After a cancel the same tap is a new start.
        await model.perform(.cancel)
        let second = Task { await model.perform(.download) { starts += 1 } }
        #expect(await eventually { await script.models.installCalls == 2 })
        #expect(starts == 2)
        await script.models.setHoldsInstall(false)
        await first.value
        await second.value
    }

    @Test func aModelWithoutASizeIsNeverDownloaded() async {
        let script = SettingsScript()
        await script.models.setFacts { $0.downloadBytes = nil }
        let model = makeModel(script)
        await model.perform(.download)
        #expect(model.gate == .factsMissing)
        #expect(await script.models.installCalls == 0)
    }

    @Test func tooLittleStorageStopsTheTapAndRoomLetsItThrough() async {
        let script = SettingsScript(storage: ScriptedStorage(free: 1000))
        let model = makeModel(script)
        await model.perform(.download)
        #expect(await script.models.installCalls == 0)
        guard case .notEnoughStorage(_, free: 1000) = model.gate else { Issue.record("\(model.gate)"); return }
        await script.storage.setFree(5_000_000_000)
        await model.perform(.download)
        #expect(await script.models.installCalls == 1)
    }

    @Test func cancelKeepsThePartAndOffersToContinue() async {
        let running = ModelSetupState.downloading(receivedBytes: 5000, totalBytes: total, fraction: 0.1)
        let script = SettingsScript(models: ScriptedModelStore(running))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == running })
        await script.models.setDetails { $0.stagedBytes = 5000 }
        await model.perform(.cancel)
        #expect(await eventually { model.presentation?.actions == [.continueDownload, .deletePartial] })
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func aFailureShowsItsReasonAndCanBeTriedAgain() async {
        let failure = ModelSetupState.failed(code: "MODEL_DOWNLOAD_FAILED", message: "The source could not be reached.")
        let script = SettingsScript()
        await script.models.script(install: [failure], error: .downloadFailed("x"))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        await model.perform(.download)
        #expect(await eventually { model.presentation?.row == failure })
        await script.models.script(install: [.ready])
        await model.perform(.tryAgain)
        #expect(await eventually { model.state == .ready })
        watching.cancel()
    }

    /// The store takes the setting to the download itself: see `MobileDataTests`.
    @Test func allowingMobileDataLeavesAWaitingDownloadToTheStore() async {
        let script = SettingsScript(models: ScriptedModelStore(.waiting(.waitingForWiFi)))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .waiting(.waitingForWiFi) })
        await model.setMobileData(true)
        #expect(script.preferences.allowCellularModelDownloads)
        #expect(await script.models.mobileDataAllowed == true)
        #expect(await script.models.cancelCalls == 0)
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func changingMobileDataWithoutADownloadStartsNone() async {
        let script = SettingsScript()
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .notInstalled })
        await model.setMobileData(true)
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func aModelInUseIsNotRemoved() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        let busy = makeModel(script, isInUse: true)
        await busy.perform(.remove)
        #expect(await script.models.removeCalls == 0)
        #expect(busy.notice != nil)
        await makeModel(script).perform(.remove)
        #expect(await script.models.removeCalls == 1)
    }

    @Test func theFilesOfAModelInUseAreNotChecked() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        let busy = makeModel(script, isInUse: true)
        await busy.perform(.checkFiles)
        #expect(await script.models.checkCalls == 0)
        #expect(busy.notice == "Model is transcribing. Wait until it finishes to check it.")
        await makeModel(script).perform(.checkFiles)
        #expect(await script.models.checkCalls == 1)
    }

    @Test func aBusyStoreIsSaidInWords() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        await script.models.setRemoveError(.busy)
        let model = makeModel(script)
        await model.perform(.remove)
        #expect(model.notice?.contains("busy") == true)
    }

    @Test func checkingFilesReportsBack() async {
        let model = makeModel(SettingsScript(models: ScriptedModelStore(.ready)))
        await model.perform(.checkFiles)
        #expect(model.notice == "All files verified.")
    }
}

/// The same setup for the models that find speakers, which transcribe nothing.
@Suite @MainActor struct SpeakerSetupTests {
    private func model(_ script: SettingsScript, isInUse: Bool = false) -> ModelSetupModel {
        ModelSetupModel(
            model: ModelSetupModel.speakers, setup: script.models, details: script.models, storage: script.storage,
            preferences: script.preferences, deviceName: "iPhone", isInUse: { isInUse }
        )
    }

    @Test func itSaysItsOwnFactsBeforeTheDownload() async {
        let model = model(SettingsScript())
        await model.refresh()
        #expect(model.facts?.name == "Speaker models" && model.facts?.downloadBytes == 21_599_417)
        #expect(model.gate == .allowed)
    }

    @Test func setUpAgainTheSwitchIsOn() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        script.preferences.findsSpeakersAutomatically = false
        await model(script, isInUse: true).perform(.remove)
        #expect(!script.preferences.findsSpeakersAutomatically, "nothing was removed")
        await model(script).perform(.remove)
        #expect(script.preferences.findsSpeakersAutomatically)
    }

    @Test func theFilesAreNotCheckedWhileSpeakersAreFound() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        let model = model(script, isInUse: true)
        await model.perform(.checkFiles)
        #expect(await script.models.checkCalls == 0)
        #expect(model.notice == "Finding speakers now. Wait until it finishes to check the models.")
    }

    @Test func removingItIsNotAboutTranscribing() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        let model = model(script, isInUse: true)
        #expect(model.removalMessage.contains("Existing speaker labels and names stay."))
        await model.perform(.remove)
        #expect(await script.models.removeCalls == 0)
        #expect(model.notice == "Finding speakers now. Wait until it finishes to remove the models.")
        let update = ModelSetupPresentation(state: .updateRequired, details: nil, deviceName: "iPhone", findsSpeakers: true)
        #expect(!update.notes.joined().contains("transcribing"))
    }
}
