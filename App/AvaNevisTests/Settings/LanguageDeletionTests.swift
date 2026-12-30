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
        #expect(deletion.notice?.contains("The language was kept") == true)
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
        #expect(deletion.notice?.contains("The language was kept") == true)
        #expect(await store.removeCalls == 0)
    }

    @Test func theRecordingBeingMadeKeepsItsModel() async {
        let store = ScriptedModelStore(separate: [persian: .ready])
        for (audioOnly, asks) in [(false, false), (true, true)] {
            let script = SettingsScript(models: store, recorder: RecorderStatus(
                phase: .recording, sessionID: CaptureSessionID(rawValue: "now"), audioOnly: audioOnly,
                transcription: TranscriptionRequest(engine: .tinyASR, language: "fa")
            ))
            script.preferences.languages.add("fa")
            let deletion = LanguageDeletion()
            await deletion.delete("fa", context(script))
            #expect((deletion.question != nil) == asks)
            #expect(script.preferences.languages.languages.isEmpty == !asks)
        }
        #expect(await store.removeCalls == 0)
    }

    @Test func aRecordingThatWaitsForItsEngineCountsAsUsingTheOneItWillGet() async {
        let (script, _) = script()
        script.preferences.lateLanguages = ["session": TranscriptionRequest(engine: .unassigned, language: "fa")]
        let deletion = LanguageDeletion()
        await deletion.delete("fa", context(script))
        #expect(deletion.question == nil && script.preferences.languages.languages == ["tr"])
    }

    @Test func twoThatShareAModelDeletedTogetherStillAskAboutIt() async throws {
        let shared = try #require(TinyASRLanguage.entry(for: "cs")).model
        try #require(TinyASRLanguage.entry(for: "sk")?.model == shared)
        let script = SettingsScript(models: ScriptedModelStore(separate: [shared: .ready]))
        for language in ["cs", "sk"] { script.preferences.languages.add(language) }
        let (one, other) = (LanguageDeletion(), LanguageDeletion())
        async let first: Void = one.delete("cs", context(script))
        async let second: Void = other.delete("sk", context(script))
        _ = await (first, second)
        #expect(script.preferences.languages.languages.count == 1)
        #expect([one.question, other.question].compactMap(\.self).map(\.asset) == [.tinyASR(shared)])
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
        #expect(question.title == "Remove TinyASR too?")
        #expect(question.both == "Delete language, remove model (\(ImportWording.size(37_800_000)))")
        let apple = LanguageDeletion.Question(language: "ja-JP", asset: .appleSpeech("ja-JP"), bytes: nil)
        #expect(apple.both == "Delete language, remove pack")
        #expect(apple.message.contains("Apple doesn’t report its size"))
    }
}
