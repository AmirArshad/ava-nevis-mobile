import AVCore
import AVModels
import Foundation
import SwiftUI
import Testing
@testable import AvaNevis

@Suite @MainActor struct LanguageDeletionTests {
    private let persian = TinyASRLanguage.entry(for: "fa")?.model ?? ModelCatalogue.parakeetV3

    private func script(_ languages: [String] = ["fa", "tr"], state: ModelSetupState = .ready) -> (SettingsScript, ScriptedModelStore) {
        let store = ScriptedModelStore(separate: [persian: state])
        let script = SettingsScript(models: store)
        for language in languages { script.preferences.languages.add(language) }
        return (script, store)
    }

    private func context(_ script: SettingsScript, services: AppServices? = nil, speech: ScriptedSpeech? = nil) -> LanguageDeletion.Context {
        let preferences = script.preferences
        return LanguageDeletion.Context(
            settings: Binding { preferences.languages } set: { preferences.languages = $0 },
            services: services ?? script.services, dependencies: script.dependencies, preferences: preferences
        )
    }

    @Test func aLanguageThatLeavesNoModelBehindGoesAtOnce() async {
        let (script, store) = script(["tr", "fa"], state: .notInstalled)
        let deletion = LanguageDeletion()
        await deletion.delete("tr", context(script))
        #expect(deletion.question == nil)
        #expect(script.preferences.languages.languages == ["fa"])
        #expect(script.preferences.languages.usual == "fa", "the next one takes over")
        #expect(await store.removeCalls == 0)
    }

    @Test func theLastUseOfAModelIsAskedAboutAndNothingChangesMeanwhile() async throws {
        let (script, store) = script()
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        let question = try #require(deletion.question)
        #expect(question.language == "fa" && question.asset == .tinyASR(persian))
        #expect((question.bytes ?? 0) > 0)
        #expect(script.preferences.languages.languages == ["fa", "tr"])
        #expect(script.preferences.languages.usual == "fa")
        deletion.cancel()
        #expect(deletion.question == nil && script.preferences.languages.languages == ["fa", "tr"])
        #expect(await store.removeCalls == 0)
    }

    @Test func theModelCanStay() async throws {
        let (script, store) = script()
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        deletion.keepModel(try #require(deletion.question), context(script))
        #expect(script.preferences.languages.languages == ["tr"])
        #expect(script.preferences.languages.usual == "tr")
        #expect(await store.removeCalls == 0)
    }

    @Test func languageAndModelGoTogether() async throws {
        let (script, store) = script()
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        await deletion.deleteBoth(try #require(deletion.question), context(script))
        #expect(script.preferences.languages.languages == ["tr"])
        #expect(await store.removed == [persian])
        #expect(deletion.notice == nil)
    }

    @Test(arguments: [ModelSetupError.busy, .downloadFailed("disk")])
    func aRemovalThatFailsKeepsTheLanguage(error: ModelSetupError) async throws {
        let (script, store) = script()
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        await store.setRemoveError(error)
        await deletion.deleteBoth(try #require(deletion.question), context(script))
        #expect(script.preferences.languages.languages == ["fa", "tr"])
        #expect(deletion.notice?.contains("Nothing was deleted") == true)
        #expect(await store.removed.isEmpty)
    }

    @Test func aModelThatARecordingStartedToNeedIsNeverRemoved() async throws {
        let (script, store) = script()
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        let question = try #require(deletion.question)
        script.preferences.lateLanguages = ["session": TranscriptionRequest(engine: .tinyASR, language: "fa")]
        await deletion.deleteBoth(question, context(script))
        #expect(script.preferences.languages.languages == ["fa", "tr"])
        #expect(deletion.notice?.contains("Nothing was deleted") == true)
        #expect(await store.removeCalls == 0)
    }

    @Test func aModelThatIsAlreadyGoneDoesNotHoldTheLanguage() async throws {
        let (script, store) = script()
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        let question = try #require(deletion.question)
        await store.set(.notInstalled, of: persian)
        await deletion.deleteBoth(question, context(script))
        #expect(script.preferences.languages.languages == ["tr"])
        #expect(await store.removeCalls == 0)
    }

    @Test func applesPackIsReleasedWithTheLanguage() async throws {
        let speech = ScriptedSpeech(.ready)
        let script = SettingsScript(speech: speech)
        script.preferences.systemLanguages = ["ja-JP"]
        script.preferences.languages.add("ja-JP")
        let deletion = LanguageDeletion()
        await deletion.delete("ja-JP", context(script))
        let question = try #require(deletion.question)
        #expect(question.asset == .appleSpeech("ja-JP") && question.bytes == nil)
        await deletion.deleteBoth(question, context(script))
        #expect(await speech.releaseCalls == 1)
        #expect(script.preferences.languages.languages.isEmpty)
    }

    @Test func theQuestionNamesTheModelTheLanguageAndTheSize() {
        let question = LanguageDeletion.Question(language: "fa", asset: .tinyASR(persian), bytes: 37_800_000)
        #expect(question.title == "Delete TinyASR for \(LanguageNames.name("fa")) too?")
        #expect(question.both == "Delete language and model (\(ImportWording.size(37_800_000)))")
        let apple = LanguageDeletion.Question(language: "ja-JP", asset: .appleSpeech("ja-JP"), bytes: nil)
        #expect(apple.both == "Delete language and model")
        #expect(apple.message.contains("Size unavailable"))
    }
}
