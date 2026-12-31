import AVCore
import AVModels
import Testing
@testable import AvaNevis

private let bonsai = ModelCatalogue.summaryBonsai
private let gemma = ModelCatalogue.summaryGemma
private let both: [ModelID: SummaryAvailability] = [bonsai: .needsSetup, gemma: .needsSetup]

@MainActor @Suite struct SummaryWayOnTests {
    private func way(
        _ availability: SummaryAvailability, writer: SummaryWriter = .apple, fit: SummaryModelFit = .fits,
        models: [ModelID: SummaryAvailability] = both, installed: [ModelID] = [], language: String? = "en-GB"
    ) -> SummaryWayOn? {
        SummaryWayOn(availability, writer: writer, fit: fit, models: models, installed: installed, language: language)
    }

    @Test func nothingWhereASummaryCanBeMadeOrOnlySetUp() {
        #expect(way(.ready) == nil)
        #expect(way(.needsSetup, writer: .downloaded(gemma)) == nil)
    }

    @Test func everyAppleProblemOffersTheOneModelForTheLanguage() {
        for problem in [SummaryAvailability.deviceNotEligible, .turnedOff, .notReady] {
            let found = way(problem)
            #expect(found?.model == bonsai)
            #expect(found?.isInstalled == false)
            #expect(found?.offersOtherOptions == true)
            #expect(found?.offersTranscript == false)
        }
        #expect(way(.unsupportedLanguage("fa"), language: nil)?.model == gemma)
        #expect(way(.deviceNotEligible, language: "fa-IR")?.model == gemma)
    }

    @Test func offIsExplainedInWordsAndGettingReadyCanBeAskedAgain() {
        #expect(way(.turnedOff)?.directions == "In the Settings app, open Apple Intelligence & Siri and turn on Apple Intelligence.")
        #expect(way(.turnedOff)?.canCheckAgain == false)
        #expect(way(.notReady)?.canCheckAgain == true)
    }

    @Test func anInstalledOneIsUsedAndPersianKeepsItsOwn() {
        #expect(way(.turnedOff, installed: [gemma])?.model == gemma)
        #expect(way(.turnedOff, installed: [gemma])?.isInstalled == true)
        #expect(way(.turnedOff, installed: [bonsai], language: "fa")?.model == gemma)
    }

    @Test func whereNoneFitsThereIsOnlyTheReasonAndTheTranscript() {
        let small = way(.deviceNotEligible, fit: .tooLittleMemory, models: [:])
        #expect(small?.model == nil)
        #expect(small?.explanation == SummaryModels.explanation(.tooLittleMemory))
        #expect(small?.offersOtherOptions == false)
        #expect(small?.offersTranscript == true)
        let none = way(.deviceNotEligible, models: [bonsai: .unsupportedLanguage("fa"), gemma: .tooLittleMemory], language: "fa")
        #expect(none?.model == nil)
        #expect(none?.explanation != nil)
    }

    @Test func tooLittleSpeechOffersNoDownload() {
        let quiet = way(.tooLittleSpeech)
        #expect(quiet?.reason == "There isn’t enough speech to summarise.")
        #expect(quiet?.model == nil)
        #expect(quiet?.offersOtherOptions == false)
        #expect(quiet?.offersTranscript == true)
    }

    @Test func choosingAModelMakesNoSummary() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let page = RecordingSummaryModel(id: RecordingID("1"), services: script.services, fit: .fits) { _ in }
        page.preferences = script.preferences
        page.use(bonsai)
        #expect(script.preferences.summaryWriter == .downloaded(bonsai))
        #expect(page.job == nil)
    }
}
