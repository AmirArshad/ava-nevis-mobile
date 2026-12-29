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
        #expect(preferences.speakerModel == community)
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
}
