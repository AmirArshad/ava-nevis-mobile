import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

private let gemma = ModelCatalogue.summaryGemma

@Suite @MainActor struct SummaryRefusalTests {
    private let store = ScriptedModelStore(separate: [:])
    private let script: SettingsScript

    init() { script = SettingsScript(models: store) }

    private func model(fit: SummaryModelFit = .fits) -> RecordingSummaryModel {
        let model = RecordingSummaryModel(id: RecordingID("1"), services: script.services, fit: fit) { _ in }
        model.preferences = script.preferences
        return model
    }

    @Test func refusalOffersWhatIsReadyByName() async {
        await store.set(.ready, of: gemma)
        let model = model()
        await model.refreshModels()
        #expect(model.offer(after: .refused, asked: .apple) == .models([gemma]))
        // Only Apple's refusal has this offer.
        #expect(model.offer(after: .busy, asked: .apple) == .retry)
        #expect(model.offer(after: .refused, asked: .downloaded(gemma)) == .retry)
    }

    @Test func withNoneReadyThereIsAWayToTheSetting() async {
        let model = model()
        await model.refreshModels()
        #expect(model.offer(after: .refused, asked: .apple) == .settings)
    }

    @Test func withTooLittleMemoryThereIsNoOffer() async {
        await store.set(.ready, of: gemma)
        let model = model(fit: .tooLittleMemory)
        await model.refreshModels()
        #expect(model.offer(after: .refused, asked: .apple) == .memory)
    }

    @Test func theWordsNameTheModelThatWasAsked() {
        for failure in [SummaryFailure.refused, .busy, .unusable] {
            let words = SummaryWording.failure(failure, writer: .downloaded(gemma))
            #expect(words.contains("Gemma 4 E4B") && !words.contains("Apple"))
        }
        let language = SummaryWording.unavailable(.unsupportedLanguage("fa"), writer: .downloaded(gemma))
        #expect(language?.contains("Gemma 4 E4B") == true)
        #expect(SummaryWording.failure(.refused).contains("Apple Intelligence"))
    }
}

@Suite @MainActor struct SpeakerLimitTests {
    private func result(_ model: String, _ count: Int) -> RecordingSpeakers.Result {
        RecordingSpeakers.Result(model: model, speakerCount: count, completedAt: nil)
    }

    @Test func saysSoOnlyWhereTheLimitWasReached() {
        let nemotron = "fluidaudio-nemotron-3-diarization"
        #expect(SpeakerWording.limitNote(result(nemotron, 8))?.contains("8") == true)
        #expect(SpeakerWording.limitNote(result(nemotron, 7)) == nil)
        #expect(SpeakerWording.limitNote(result(SpeakerEngineName.model, 9)) == nil)
        #expect(SpeakerWording.limitNote(nil) == nil)
    }
}
