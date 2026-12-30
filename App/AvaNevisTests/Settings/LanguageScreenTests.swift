import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

@Suite @MainActor struct LanguageScreenTests {
    private let table = EngineTable(apple: ["de-DE", "en-GB", "en-US", "ja-JP"])

    @Test func thePhonesLanguagesAreProposedInItsOrderAndOnce() {
        #expect(LanguageNames.ofPhone(["fa-IR", "en-GB", "en-US", "sr-Latn-RS"], table: table) == ["fa", "en-GB", "en-US", "sr-Latn"])
        #expect(LanguageNames.ofPhone(["de-CH", "de-DE"], table: EngineTable(apple: [])) == ["de"])
    }

    @Test func theScriptOfThePhoneCounts() {
        let chinese = EngineTable(apple: ["zh-Hans-CN", "zh-Hant-TW", "yue-HK"])
        #expect(LanguageNames.ofPhone(["zh-Hant-TW", "zh-Hans-CN"], table: chinese) == ["zh-Hant-TW", "zh-Hans-CN"])
        #expect(LanguageNames.ofPhone(["zh-Hant-HK"], table: chinese) == ["zh-Hant-TW"])
        #expect(LanguageNames.ofPhone(["zh-Hant-TW"], table: EngineTable(apple: ["zh-CN", "zh-TW"])) == ["zh-TW"])
        #expect(LanguageNames.ofPhone(["yue-Hant-HK"], table: chinese) == ["yue-HK"])
        #expect(LanguageNames.ofPhone(["zh-Hant-TW"], table: EngineTable(apple: nil)) == ["zh"])
    }

    @Test func everyLanguageOfTheSystemCanBeAdded() {
        let one = LanguageNames.all(EngineTable(apple: ["yue-HK", "de-DE"]))
        #expect(one.contains("yue-HK"))
        // One country of a language that is there anyway adds nothing.
        #expect(one.contains("de") && !one.contains("de-DE"))
        #expect(LanguageNames.all(EngineTable(apple: ["yue"])).contains("yue"))
        let several = LanguageNames.all(table)
        #expect(several.contains("en-GB") && several.contains("en-US") && !several.contains("en"))
        #expect(!LanguageNames.all(EngineTable(apple: nil)).contains("yue-HK"))
    }

    /// Claimed by an earlier version, which kept no list of its packs.
    @Test func aPackFromBeforeCanStillBeRemoved() async {
        let speech = ScriptedSpeech()
        await speech.set(reserved: ["de-DE", "ja-JP"])
        #expect(await LanguageDownloads.claimed(besides: [], speech: speech) == ["de-DE", "ja-JP"])
        #expect(await LanguageDownloads.claimed(besides: ["ja-JP"], speech: speech) == ["de-DE"])
    }

    @Test func theSettingsRowSaysTheUsualLanguageAndHowManyMore() {
        var settings = LanguageSettings()
        #expect(LanguageNames.summary(settings, table: table) == "Choose language")
        settings.add("fa")
        #expect(LanguageNames.summary(settings, table: table) == LanguageNames.name("fa"))
        settings.add("de")
        settings.add("el")
        #expect(LanguageNames.summary(settings, table: table) == "\(LanguageNames.name("fa")) + 2")
    }

    @Test func theSettingsRowLeavesOutTheCountryOnlyBesideOthers() {
        var settings = LanguageSettings()
        settings.add("en-GB")
        #expect(LanguageNames.summary(settings, table: table) == LanguageNames.name("en-GB"))
        settings.add("fa")
        settings.add("de")
        #expect(LanguageNames.summary(settings, table: table) == "\(LanguageNames.name("en")) + 2")
    }

    @Test func aDownloadIsNamedByTheChosenLanguagesNotByItsFile() {
        var settings = LanguageSettings()
        settings.add("el")
        let needed = LanguageDownloads.needed(settings, table: table)
        #expect(needed.count == 1)
        #expect(LanguageNames.asset(needed[0].asset, languages: needed[0].languages) == "TinyASR · \(LanguageNames.name("el"))")
    }

    /// Nothing is offered for download because of a table the person has not seen.
    @Test func anEarlierChoiceNeedsOnlyWhatItUsed() {
        let kept = LanguageSettings.reading(engine: .parakeetV3, language: "fa", firstLaunchDone: true)
        #expect(LanguageDownloads.needed(kept, table: table).map(\.asset) == [.parakeet])
        let none = LanguageSettings.reading(engine: nil, language: "fa", firstLaunchDone: true)
        #expect(LanguageDownloads.needed(none, table: table).isEmpty)
    }

    private func leftover(_ language: String, _ script: SettingsScript, _ services: AppServices? = nil) async -> SpeechAsset? {
        let preferences = script.preferences
        return await AssetUse.leftover(
            byRemoving: language, from: preferences.languages, services: services ?? script.services, preferences: preferences,
            speech: script.dependencies.speech
        )
    }

    @Test func anInstalledModelNoLanguageNeedsIsLeftOver() async throws {
        let persian = try #require(TinyASRLanguage.entry(for: "fa")).model
        let store = ScriptedModelStore(separate: [persian: .ready])
        let script = SettingsScript(models: store)
        for language in ["fa", "tr", "az"] { script.preferences.languages.add(language) }
        #expect(await leftover("fa", script) == .tinyASR(persian))
        // Not installed, shared, and not on the list.
        #expect(await leftover("tr", script) == nil)
        #expect(await leftover("de", script) == nil)
        // Its files are there, and an update cannot keep them from going.
        await store.set(.updateRequired, of: persian)
        #expect(await leftover("fa", script) == .tinyASR(persian))
        await store.set(.waiting(.waitingForWiFi), of: persian)
        #expect(await leftover("fa", script) == nil)
    }

    @Test func aModelThatARecordingWaitsForIsNotLeftOver() async throws {
        let persian = try #require(TinyASRLanguage.entry(for: "fa")).model
        let script = SettingsScript(models: ScriptedModelStore(separate: [persian: .ready]))
        script.preferences.languages.add("fa")
        script.preferences.lateLanguages = ["session": TranscriptionRequest(engine: .tinyASR, language: "fa")]
        #expect(await leftover("fa", script) == nil)
        script.preferences.lateLanguages = ["session": TranscriptionRequest(engine: .parakeetV3)]
        #expect(await leftover("fa", script) == .tinyASR(persian))

        var waiting = sample("a")
        waiting.transcription = .pending
        waiting.transcriptionRequest = TranscriptionRequest(engine: .tinyASR, language: "fa")
        func services(_ recording: Recording) -> AppServices {
            AppServices(
                recorder: RecorderDouble(), library: LibraryDouble([recording]), transcription: TranscriptionDouble(),
                models: script.services.models, audioDecoder: NoAudioDecoder(), directories: .temporary()
            )
        }
        #expect(await leftover("fa", script, services(waiting)) == nil)
        waiting.transcription = .completed
        #expect(await leftover("fa", script, services(waiting)) == .tinyASR(persian))
    }

    @Test func firstLaunchKeepsNothingUntilAskedTo() {
        let script = SettingsScript()
        let model = FirstLaunchModel(preferences: script.preferences) {}
        model.propose(["fa-IR", "de-DE"])
        #expect(model.draft.languages == ["fa", "de-DE"] || model.draft.languages == ["fa", "de"])
        #expect(model.draft.usual == "fa")
        #expect(script.preferences.languages == LanguageSettings())
        model.draft.remove("de-DE")
        model.propose(["ja-JP"])
        #expect(!model.draft.languages.contains("ja"))
        model.keepLanguages()
        #expect(script.preferences.languages == model.draft)
    }
}

@Suite @MainActor struct SpeechLanguageTests {
    @Test func installIsNotCalledBeforeAgreement() async {
        let speech = ScriptedSpeech()
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone")
        let watching = Task { await model.observe("en-GB") }
        #expect(await eventually { model.state == .notInstalled })
        #expect(model.presentation?.showsFacts == true)
        #expect(await speech.installCalls.isEmpty)
        await model.perform(.download)
        #expect(await speech.installCalls == ["en-GB"])
        #expect(await eventually { model.state == .ready })
        watching.cancel()
    }

    @Test func noStateEverShowsASize() async {
        let states: [ModelSetupState] = [
            .notInstalled, .waiting(.waitingForConnection), .downloading(receivedBytes: 123_456, totalBytes: nil, fraction: 0.4),
            .verifying, .preparing, .ready, .removing, .failed(code: "APPLE_SPEECH_INSTALL_FAILED", message: "No."),
        ]
        for state in states {
            let words = SpeechLanguagePresentation(state: state, deviceName: "iPhone").notes.joined()
            #expect(words.firstMatch(of: /\d/) == nil)
        }
        let model = SpeechLanguageModel(speech: ScriptedSpeech(), deviceName: "iPhone")
        let watching = Task { await model.observe("en-GB") }
        #expect(await eventually { model.descriptor != nil })
        #expect(model.descriptor?.downloadSize == nil)
        #expect(model.descriptor?.kind == .systemAsset)
        watching.cancel()
    }

    @Test func everyStateOffersItsActions() {
        func actions(_ state: ModelSetupState) -> [SpeechLanguagePresentation.Action] {
            SpeechLanguagePresentation(state: state, deviceName: "iPhone").actions
        }
        #expect(actions(.notInstalled) == [.download])
        #expect(actions(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0)) == [.cancel])
        #expect(actions(.ready) == [.release])
        #expect(actions(.failed(code: "APPLE_SPEECH_INSTALL_FAILED", message: "x")) == [.tryAgain])
        #expect(actions(.failed(code: "APPLE_SPEECH_UNSUPPORTED", message: "x")).isEmpty)
    }

    @Test func anUnsupportedLanguageOffersNothing() async {
        let speech = ScriptedSpeech()
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone")
        await model.observe("fa")
        #expect(model.isUnsupported)
        #expect(model.presentation == nil)
        await model.perform(.download)
        #expect(await speech.installCalls.isEmpty)
    }

    @Test func cancelAndReleaseReachTheSystem() async {
        let speech = ScriptedSpeech(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0.2))
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone")
        let watching = Task { await model.observe("en-GB") }
        #expect(await eventually { model.state != nil })
        await model.perform(.cancel)
        #expect(await speech.cancelCalls == 1)
        await model.perform(.release)
        #expect(await speech.releaseCalls == 1)
        #expect(model.notice == "Language pack removed from AvaNevis. The system deletes it once no other app needs it.")
        watching.cancel()
    }
}

@Suite struct LicenceTests {
    @Test @MainActor func everyNoticeIsInTheBuild() async throws {
        let entries = try LicenceEntry.all(models: await ScriptedModelStore().models())
        #expect(entries.map(\.name).prefix(4) == ["AvaNevis", "FluidAudio", "fastcluster", "VBx"])
        #expect(entries.count == 26)
        #expect(entries.first { $0.name == "Cascadia Mono" }?.text?.contains("SIL OPEN FONT LICENSE Version 1.1") == true)
        #expect(entries.first { $0.name == "Vazirmatn" }?.text?.contains("SIL OPEN FONT LICENSE Version 1.1") == true)
        #expect(entries.first { $0.name == "Parakeet v3" }?.credit?.contains("NVIDIA") == true)
        #expect(entries.first { $0.name == "Speaker models" }?.credit?.contains("pyannote") == true)
        #expect(entries.first { $0.name == "Nemotron 3" }?.credit?.contains("NVIDIA") == true)
        #expect(entries.first { $0.name == "Bonsai 2 9B" }?.credit?.contains("Prism ML") == true)
        #expect(entries.first { $0.name == "Gemma 4 E4B" }?.credit?.contains("Google") == true)
        #expect(entries.first { $0.name == "llama.cpp" }?.license == "MIT")
        #expect(entries.first { $0.name == "TinyASR" }?.license == "Apache-2.0")
        #expect(entries.first { $0.name == "TinyASR models" }?.credit?.contains("Silero Team") == true)
        #expect(entries.first { $0.name == "Silero VAD" }?.license == "MIT")
        // The downloads carry no text of their own.
        let downloads = ["Parakeet v3", "Speaker models", "Nemotron 3", "Bonsai 2 9B", "Gemma 4 E4B", "TinyASR models"]
        for entry in entries where !downloads.contains(entry.name) && entry.license != "Public domain" { #expect((entry.text ?? "").count > 500, "\(entry.name)") }
    }
}
