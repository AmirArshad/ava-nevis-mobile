import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

private let bonsai = ModelCatalogue.summaryBonsai
private let gemma = ModelCatalogue.summaryGemma
private let community = ModelCatalogue.speakers
private let nemotron = ModelCatalogue.speakersNemotron

@Suite @MainActor struct ModelChoiceTests {
    private let store = ScriptedModelStore(separate: [:])
    private let script: SettingsScript

    init() { script = SettingsScript(models: store) }

    private var preferences: AppPreferences { script.preferences }

    private func model(_ id: ModelID, apple: Bool = true) async -> ModelSetupModel {
        let model = ModelSetupModel(model: id, services: script.services, dependencies: script.dependencies, preferences: preferences)
        model.isAppleAvailable = { apple }
        await model.load()
        return model
    }

    @Test func downloadedModelsAreOfferedOnlyWhereTheyFit() {
        #expect(SummaryModels.explanation(.fits) == nil)
        #expect(SummaryModels.explanation(.tooLittleMemory) != nil)
        // Not known is never yes.
        #expect(SummaryModels.explanation(.unknown) != nil)
        #expect(SummaryModels.explanation(.unknown) != SummaryModels.explanation(.tooLittleMemory))
        #expect(SummaryModels.name(.downloaded(gemma)) == "Gemma 4 E4B")
        #expect(SummaryModels.name(.apple) == "Apple Intelligence")
    }

    @Test func aDownloadedAndCheckedModelIsChosen() async {
        await store.script(install: [.verifying, .ready])
        let setup = await model(gemma)
        await setup.perform(.download)
        #expect(preferences.summaryWriter == .downloaded(gemma))
        #expect(preferences.wantedSummaryModel == nil)
    }

    /// As after removing the only other speaker model: setting one up again is a new start.
    @Test func withoutAnySpeakerModelTheSwitchIsOnAgain() async {
        await store.set(.ready, of: nemotron)
        preferences.speakerModel = nemotron
        preferences.findsSpeakersAutomatically = false
        await model(nemotron).perform(.remove)
        #expect(await store.removed == [nemotron])
        #expect(preferences.speakerModel == nil && preferences.findsSpeakersAutomatically)
    }

    @Test func removingAModelThatIsNotChosenLeavesTheSwitch() async {
        await store.set(.ready, of: community)
        await store.set(.ready, of: nemotron)
        preferences.speakerModel = community
        preferences.findsSpeakersAutomatically = false
        await model(nemotron).perform(.remove)
        #expect(await store.removed == [nemotron])
        #expect(preferences.speakerModel == community && !preferences.findsSpeakersAutomatically)
    }

    @Test func aFailedOrCancelledDownloadLeavesTheChoice() async {
        await store.script(install: [.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)])
        let setup = await model(gemma)
        await setup.perform(.download)
        #expect(preferences.summaryWriter == .apple && preferences.wantedSummaryModel == gemma)
        await setup.perform(.cancel)
        #expect(preferences.wantedSummaryModel == nil)
        // Ready later, without anybody having asked: not chosen in silence.
        await store.set(.ready, of: gemma)
        await ModelChoices.adopt(preferences, models: store)
        #expect(preferences.summaryWriter == .apple)

        await store.set(.notInstalled, of: gemma)
        await store.script(install: [.failed(code: "X", message: "No.")], error: .downloadFailed("No."))
        await setup.perform(.download)
        #expect(preferences.summaryWriter == .apple && preferences.wantedSummaryModel == nil)
    }

    @Test func theWishOutlivesTheApp() async {
        preferences.wantedSummaryModel = bonsai
        await store.set(.ready, of: bonsai)
        await ModelChoices.adopt(preferences, models: store)
        #expect(preferences.summaryWriter == .downloaded(bonsai) && preferences.wantedSummaryModel == nil)
    }

    @Test func aChoiceByTapDropsTheWish() {
        preferences.wantedSummaryModel = bonsai
        ModelChoices.choose(.apple, preferences)
        #expect(preferences.wantedSummaryModel == nil)
    }

    @Test func theChosenSummaryModelAsksForAnotherChoiceFirst() async {
        await store.set(.ready, of: gemma)
        preferences.summaryWriter = .downloaded(gemma)
        let setup = await model(gemma)
        #expect(setup.removal.blocked != nil)
        await setup.perform(.remove)
        #expect(await store.removeCalls == 0)
        #expect(preferences.summaryWriter == .downloaded(gemma))
    }

    @Test func withNothingElseToChooseRemovingSaysWhatFollows() async {
        await store.set(.ready, of: gemma)
        preferences.summaryWriter = .downloaded(gemma)
        let setup = await model(gemma, apple: false)
        #expect(setup.removal.blocked == nil)
        #expect(setup.removalMessage.contains("Apple Intelligence"))
        await setup.perform(.remove)
        #expect(preferences.summaryWriter == .apple)
    }

    @Test func nemotronNeedsBothAndShowsTheSum() async throws {
        let catalogue = try ModelCatalogue.bundled()
        let own = try #require(catalogue[nemotron]).totalSizeBytes
        let other = try #require(catalogue[community]).totalSizeBytes
        let setup = await model(nemotron)
        #expect(setup.facts?.downloadBytes == own + other)
        #expect(setup.details?.totalBytes == own + other)
        await store.set(.ready, of: community)
        await setup.refresh()
        #expect(setup.facts?.downloadBytes == own)
    }

    @Test func oneTapDownloadsBothAndOnlyThenChooses() async {
        await store.script(install: [.ready])
        let setup = await model(nemotron)
        await setup.perform(.download)
        #expect(await store.installed == [community, nemotron])
        #expect(preferences.speakerModel == nemotron)
    }

    @Test func aDownloadThatStopsPartwayChoosesNothing() async {
        await store.script(install: [.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)])
        let setup = await model(nemotron)
        await setup.perform(.download)
        #expect(await store.installed == [community])
        #expect(preferences.speakerModel == nil)
    }

    @Test func theDependencyStaysWhileItIsNeeded() async {
        await store.set(.ready, of: community)
        await store.set(.ready, of: nemotron)
        preferences.speakerModel = nemotron
        let setup = await model(community)
        #expect(setup.removal.blocked != nil)
        await setup.perform(.remove)
        #expect(await store.removeCalls == 0)
        // The chosen one asks for another choice first.
        let second = await model(nemotron)
        #expect(second.removal.blocked != nil)
        preferences.speakerModel = community
        await second.refresh()
        #expect(second.removal.blocked == nil)
    }

    @Test(arguments: [ModelSetupState.removing, .failed(code: ModelSetupPresentation.removeFailedCode, message: "No.")])
    func theDependencyStaysUntilTheOtherIsReallyGone(state: ModelSetupState) {
        #expect(ModelRemoval.of(community, isChosen: true, hasOtherChoice: false, nemotron: state).blocked != nil)
        #expect(ModelRemoval.of(community, isChosen: true, hasOtherChoice: false, nemotron: .notInstalled).blocked == nil)
    }

    /// Only Community-1 waits for Wi-Fi. Nemotron 3's page shows that, and its switch does not
    /// begin the download nobody asked for.
    @Test func theSwitchOnNemotronsPageStartsNothing() async {
        await store.set(.waiting(.waitingForWiFi), of: community)
        let setup = await model(nemotron)
        #expect(setup.state == .waiting(.waitingForWiFi))
        await setup.setMobileData(true)
        #expect(await store.installed.isEmpty)
        #expect(await store.mobileDataAllowed == true)

        // From the page of a model at rest as well: another one may be on its way.
        let idle = await model(bonsai)
        await idle.setMobileData(false)
        #expect(await store.mobileDataAllowed == false)
    }

    @Test(arguments: [[community], [nemotron], [community, nemotron]])
    func deletingAPartTakesOnlyWhatIsStaged(parts: [ModelID]) async {
        for part in parts { await store.set(staged: 5, of: part) }
        let setup = await model(nemotron)
        #expect(setup.presentation?.actions == [.continueDownload, .deletePartial])
        await setup.perform(.deletePartial)
        #expect(await store.deletedParts == parts)
        #expect(await store.removed.isEmpty)
    }

    @Test(arguments: [ModelSetupState.notInstalled, .waiting(.waitingForWiFi), .failed(code: "MODEL_STORAGE_LOW", message: "Full."),
                      .failed(code: ModelSetupPresentation.removeFailedCode, message: "No.")])
    func installedNemotronIsRemovedWhateverTheOtherIs(other: ModelSetupState) async throws {
        await store.set(.ready, of: nemotron)
        await store.set(other, of: community)
        preferences.speakerModel = nemotron
        let setup = await model(nemotron)
        let actions = try #require(setup.presentation?.actions)
        #expect(actions.contains(.remove) && !actions.contains(.tryRemovingAgain))
        #expect(setup.removal.blocked == nil)
        // Its own size, not that of what is missing.
        let own = try #require(try ModelCatalogue.bundled()[nemotron]).totalSizeBytes
        #expect(setup.removalMessage.contains(ModelSetupPresentation.bytes(own)))
        await setup.perform(.remove)
        #expect(await store.removed == [nemotron])
        #expect(preferences.speakerModel == nil)
    }

    @Test func noSpeakerModelIsChosenUntilOneIsSetUp() async {
        #expect(preferences.speakerModel == nil)
        await store.script(install: [.verifying, .ready])
        let setup = await model(community)
        await setup.perform(.download)
        #expect(preferences.speakerModel == community)
        await setup.perform(.remove)
        #expect(await store.removed == [community])
        #expect(preferences.speakerModel == nil)
    }

    @Test func aWishWithoutADownloadDoesNotKeepCommunity() async {
        await store.set(.ready, of: community)
        preferences.wantedSpeakerModel = nemotron
        let setup = await model(community)
        #expect(setup.removal.blocked == nil)
        await setup.perform(.remove)
        #expect(await store.removed == [community])
        #expect(preferences.wantedSpeakerModel == nil)

        // One that runs does.
        await store.set(.ready, of: community)
        await store.set(.waiting(.waitingForWiFi), of: nemotron)
        await setup.refresh()
        #expect(setup.removal.blocked != nil)
    }

    @Test func aButtonThatAlsoChoosesSaysSo() async {
        await store.set(staged: 5, of: gemma)
        let setup = await model(gemma)
        #expect(setup.title(of: .continueDownload) == "Continue and use")
        #expect(setup.title(of: .tryAgain) == "Try again and use")
        #expect(setup.presentation?.notes.contains { $0.contains("Continue and use") } == true)

        // Chosen already: the words stay.
        preferences.summaryWriter = .downloaded(gemma)
        #expect(setup.title(of: .continueDownload) == "Continue download")
        #expect(setup.title(of: .tryAgain) == "Try again")
    }

    /// The rest of an update repairs what is there. The later choice stays.
    @Test func continuingAnUpdateChoosesNothing() async {
        await store.set(.updateRequired, of: gemma)
        await store.set(staged: 5, of: gemma)
        await store.script(install: [.ready])
        let setup = await model(gemma)
        #expect(setup.presentation?.actions.first == .continueDownload)
        #expect(setup.title(of: .continueDownload) == "Continue download")
        await setup.perform(.continueDownload)
        #expect(await store.installed == [gemma])
        #expect(preferences.summaryWriter == .apple)
    }

    /// The page then shows what the missing Community-1 needs, and it is an update all the same.
    @Test func anUpdateOfNemotronWithoutCommunityChoosesNothing() async {
        await store.set(.updateRequired, of: nemotron)
        await store.set(staged: 5, of: nemotron)
        let setup = await model(nemotron)
        #expect(setup.state == .notInstalled)
        #expect(setup.title(of: .continueDownload) == "Continue download")
        await setup.perform(.continueDownload)
        #expect(preferences.wantedSpeakerModel == nil && preferences.speakerModel == nil)
    }

    /// Asked on one page, cancelled on another before the first answer of the store.
    @Test func aCancelBeforeTheDownloadBeginsWins() async {
        let problems = script.dependencies.downloadProblems
        let storage = HeldStorage()
        let asking = ModelSetupModel(
            model: gemma, setup: store, details: store, storage: storage, preferences: preferences, deviceName: "iPhone", problems: problems
        )
        let other = await model(gemma)
        let download = Task { await asking.perform(.download) }
        #expect(await eventually { await storage.isHolding })
        await other.perform(.cancel)
        await storage.release()
        await download.value
        #expect(await store.installed.isEmpty)
        #expect(preferences.wantedSummaryModel == nil)
    }

    @Test func aFinishedWishIsAdoptedBeforeSpeakersAreFound() async {
        actor Service: SpeakerService {
            var calls: [String] = []
            func setAutomatic(_ isOn: Bool) { calls.append("automatic \(isOn)") }
            func setModel(_ model: ModelID?) { calls.append("model \(model.map(String.init(describing:)) ?? "none")") }
            func availability() -> SpeakerAvailability { .ready }
            func start(_ id: RecordingID, _ request: SpeakerRequest) {}
            func cancel(_ id: RecordingID) {}
            func dropAfterSetup(of models: [ModelID]) async {}
            func jobState(for id: RecordingID) -> SpeakerJobState? { nil }
            func jobStates() -> [RecordingID: SpeakerJobState] { [:] }
            func jobUpdates() -> AsyncStream<SpeakerJobUpdate> { AsyncStream { $0.finish() } }
        }
        let service = Service()
        await store.set(.ready, of: community)
        await store.set(.ready, of: nemotron)
        preferences.wantedSpeakerModel = nemotron
        await ModelChoices.prepare(service, preferences, models: store)
        #expect(await service.calls == ["model \(nemotron)", "automatic true"])
        #expect(preferences.speakerModel == nemotron && preferences.wantedSpeakerModel == nil)
    }

    @Test func theStatusOfARowFollowsStateAndChoice() {
        func status(_ state: ModelSetupState?, partly: Bool = false, chosen: Bool) -> ChoiceStatus {
            ChoiceStatus(state: state, isPartly: partly, isChosen: chosen)
        }
        #expect(status(nil, chosen: true) == .checking)
        #expect(status(.ready, chosen: true) == .chosen && status(.preparing, chosen: true) == .chosen)
        // Installed and not in use, also the one a stopped download left behind.
        #expect(status(.ready, chosen: false) == .ready && status(.preparing, chosen: false) == .ready)
        #expect(status(.notInstalled, chosen: false) == .notSetUp)
        #expect(status(.notInstalled, partly: true, chosen: false) == .partly)
        // Without its files the chosen one is never ticked, whatever was kept of them.
        #expect(status(.notInstalled, chosen: true) == .chosenNeedsSetup)
        #expect(status(.notInstalled, partly: true, chosen: true) == .chosenNeedsSetup)
        #expect(status(.updateRequired, chosen: true) == .state(.updateRequired))
        #expect(ChoiceStatus.apple(isKnown: false, problem: nil, isChosen: true) == .checking)
        #expect(ChoiceStatus.apple(isKnown: true, problem: nil, isChosen: true) == .chosen)
        #expect(ChoiceStatus.apple(isKnown: true, problem: nil, isChosen: false) == .ready)
        #expect(ChoiceStatus.apple(isKnown: true, problem: .turnedOff, isChosen: true) == nil)
    }

    @Test func aStateWithASentenceOfItsOwnNeedsTheWidth() {
        #expect(ModelSetupState.waiting(.waitingForWiFi).needsWidth)
        #expect(ModelSetupState.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5).needsWidth)
        #expect(ModelSetupState.failed(code: "X", message: "No.").needsWidth)
        #expect(!ModelSetupState.ready.needsWidth && !ModelSetupState.updateRequired.needsWidth)
    }

    /// The size leads with the purpose, and only what is still to come is counted.
    @Test func aSpeakerRowSaysWhyAndWhatIsStillToDownload() async throws {
        let catalogue = try ModelCatalogue.bundled()
        let own = try #require(catalogue[nemotron]).totalSizeBytes
        let other = try #require(catalogue[community]).totalSizeBytes
        let setup = await model(nemotron)
        #expect(setup.speakerLead == "Recommended · " + ModelSetupPresentation.bytes(own + other))
        await store.set(.ready, of: community)
        await setup.load()
        #expect(setup.speakerLead == "Recommended · " + ModelSetupPresentation.bytes(own))
        #expect(SpeakerModels.second(nemotron) == "Nemotron 3 · For up to 8 people")
        #expect(SpeakerModels.second(community) == "Community-1 · Also for groups of more than 8 people")
        #expect(SpeakerModels.offered == [nemotron, community])
        // The rows say what the code can do.
        #expect(SpeakerEngineName.mostSpeakers(SpeakerEngineName.nemotron) == 8 && SpeakerEngineName.mostSpeakers(SpeakerEngineName.model) == nil)
        for id in SpeakerModels.all { #expect(ModelChoices.about(id)?.contains(SpeakerModels.name(nemotron)) == false) }
        for id in ModelCatalogue.summaryModels { #expect(ModelChoices.about(id)?.contains(/Gemma|Bonsai/) == false) }
    }

    @Test(arguments: [
        // Chosen, wished for, Community-1, Nemotron 3 with what it needs, the one offered.
        (nil, nil, .notInstalled, .notInstalled, nemotron),
        (nil, nil, .ready, .notInstalled, community),
        (nil, nil, .updateRequired, .notInstalled, community),
        (nil, nil, .ready, .ready, nemotron),
        (nil, nil, .ready, .failed(code: "X", message: "No."), nemotron),
        (community, nil, .ready, .ready, community),
        (community, nil, .notInstalled, .notInstalled, community),
        (community, nemotron, .ready, .notInstalled, community),
        (nil, community, .notInstalled, .notInstalled, community),
    ] as [(ModelID?, ModelID?, ModelSetupState, ModelSetupState, ModelID)])
    func whoHasAModelKeepsItAndTheOthersAreOfferedOne(
        chosen: ModelID?, wanted: ModelID?, one: ModelSetupState, two: ModelSetupState, offered: ModelID
    ) {
        #expect(SpeakerModels.suggested(chosen: chosen, wanted: wanted, states: [community: one, nemotron: two]) == offered)
    }

    @Test func everyRowLeadsWithPurposeAndSizeFromTheCatalogue() async throws {
        let catalogue = try ModelCatalogue.bundled()
        func size(_ id: ModelID) throws -> String { ModelSetupPresentation.bytes(try #require(catalogue[id]).totalSizeBytes) }
        #expect(SpeakerModels.name(nemotron) == "Nemotron 3")
        let setup = await model(community)
        #expect(setup.speakerLead == "Smaller download · " + (try size(community)))
        #expect(SummaryModels.lead(.apple) == "No download needed")
        #expect(SummaryModels.lead(.downloaded(bonsai)) == "Smaller download · " + (try size(bonsai)))
        #expect(ModelChoices.download(SummaryModels.size(bonsai)) == "One-time download · " + (try size(bonsai)), "nothing to compare it with")
        #expect(SummaryModels.lead(.downloaded(gemma)) == "Better for Persian · " + (try size(gemma)))
        // The model's page says more.
        for id in [community, nemotron, bonsai, gemma] { #expect(ModelChoices.about(id) != nil) }
        #expect(ModelChoices.about(ModelCatalogue.parakeetV3) == nil)
    }

    @Test func theDownloadThatFitsTheLanguageComesFirst() {
        #expect(SummaryModels.ordered(for: "fa") == [gemma, bonsai])
        #expect(SummaryModels.ordered(for: "en-GB") == [bonsai, gemma])
        #expect(SummaryModels.ordered(for: nil) == [bonsai, gemma])
        #expect(Set(SummaryModels.ordered(for: "fa")) == Set(ModelCatalogue.summaryModels))
    }

    /// No button leads to the system's switch, so the way is written.
    @Test func anUnavailableSystemModelSaysWhatToDo() {
        let off = AppleModelNotice(.turnedOff)
        #expect(off?.reason == "Apple Intelligence is off.")
        #expect(off?.directions == "In the Settings app, open Apple Intelligence & Siri and turn on Apple Intelligence.")
        #expect(off?.canCheckAgain == false)
        let preparing = AppleModelNotice(.notReady)
        #expect(preparing?.reason == "Apple Intelligence is getting ready.")
        #expect(preparing?.canCheckAgain == true)
        let never = AppleModelNotice(.deviceNotEligible)
        #expect(never?.reason == SummaryWording.unavailable(.deviceNotEligible))
        #expect(never?.directions == nil && never?.canCheckAgain == false)
        #expect(AppleModelNotice(.ready) == nil)
    }

    @Test(arguments: [
        // Chosen, wished for, Community-1, Nemotron 3, the row.
        (nil, nil, .notInstalled, .notInstalled, SpeakerRow.notSetUp),
        (nil, nil, nil, nil, .checking),
        (nil, nil, .ready, .notInstalled, .notSetUp),
        (nil, nil, .ready, .ready, .notSetUp),
        (nil, nemotron, .ready, .downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5), .model(nemotron)),
        (nil, community, .waiting(.waitingForWiFi), .notInstalled, .model(community)),
        // A stopped download leaves Community-1.
        (nil, nemotron, .ready, .notInstalled, .notSetUp),
        (nil, nemotron, .notInstalled, .notInstalled, .model(nemotron)),
        (community, nil, .ready, .notInstalled, .model(community)),
        (nil, nil, .updateRequired, .notInstalled, .notSetUp),
        (nemotron, nil, .ready, .notInstalled, .model(nemotron)),
        (community, nemotron, .ready, .downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5), .model(community)),
    ] as [(ModelID?, ModelID?, ModelSetupState?, ModelSetupState?, SpeakerRow)])
    func theSettingsRowForSpeakers(chosen: ModelID?, wanted: ModelID?, one: ModelSetupState?, two: ModelSetupState?, row: SpeakerRow) {
        #expect(SpeakerRow(chosen: chosen, wanted: wanted, community: one, nemotron: two) == row)
    }

    @Test(arguments: [
        // Removed, chosen, the other one is installed: what is chosen afterwards, `removed == false` when it is refused.
        (community, community, false, true, nil),
        (community, nil, false, true, nil),
        (community, nil, true, false, nil),
        (community, community, true, false, community),
        (community, nemotron, true, false, nemotron),
        (nemotron, nemotron, true, false, nemotron),
        (nemotron, community, true, true, community),
        (nemotron, nil, true, true, nil),
        (nemotron, nemotron, false, true, nil),
    ] as [(ModelID, ModelID?, Bool, Bool, ModelID?)])
    func removingASpeakerModel(removed: ModelID, chosen: ModelID?, hasOther: Bool, isAllowed: Bool, after: ModelID?) async {
        await store.set(.ready, of: removed)
        if hasOther { await store.set(.ready, of: removed == community ? nemotron : community) }
        preferences.speakerModel = chosen
        let setup = await model(removed)
        await setup.perform(.remove)
        #expect(await store.removed == (isAllowed ? [removed] : []))
        #expect(preferences.speakerModel == after)
        #expect(!setup.removalMessage.contains("goes back"))
    }

    @Test func greenIsOnlyForASetupThatFinishedHere() async {
        await store.set(.ready, of: gemma)
        let installed = await model(gemma)
        let looking = Task { await installed.observe() }
        #expect(await eventually { installed.state == .ready })
        #expect(!installed.justFinished)
        await store.set(.verifying, of: gemma)
        #expect(await eventually { installed.state == .verifying })
        await store.set(.ready, of: gemma)
        #expect(await eventually { installed.justFinished })
        looking.cancel()
        // Coming back to the page is no news.
        let again = Task { await installed.observe() }
        #expect(await eventually { !installed.justFinished })
        again.cancel()
    }
}

/// Answers once released.
private actor HeldStorage: StorageReporting {
    private var held: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var isHolding: Bool { held != nil }
    func release() { isOpen = true; held?.resume(); held = nil }
    func freeBytes() async -> Int64? {
        if !isOpen { await withCheckedContinuation { held = $0 } }
        return nil
    }
    func usage() -> StorageUsage { StorageUsage(recordings: 0, recentlyDeleted: nil, models: 0, exports: 0, free: nil) }
    func prepareExports() {}
    func exportedFiles() -> ExportedFiles { ExportedFiles() }
    func deleteExportedFiles() {}
}
