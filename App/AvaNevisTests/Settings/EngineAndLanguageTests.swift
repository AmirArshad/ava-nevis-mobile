import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor
private func makeChoice(_ script: SettingsScript, deviceLanguages: [String] = ["en-GB"]) -> EngineChoiceModel {
    EngineChoiceModel(
        transcription: script.services.transcription, preferences: script.preferences,
        deviceName: "iPhone", deviceLanguages: deviceLanguages
    )
}

@Suite @MainActor struct AvailabilityWordingTests {
    private func say(_ availability: EngineAvailability?, _ engine: EngineID, _ language: String? = "en") -> AvailabilityWording {
        AvailabilityWording(availability, engine: engine, language: language, deviceName: "iPhone")
    }

    @Test func everyCaseHasWords() {
        #expect(say(.ready, .parakeetV3).text == "Ready on this iPhone")
        #expect(say(.ready, .parakeetV3).tone == .success)
        #expect(say(.needsSetup, .parakeetV3).text == "Needs a download first")
        #expect(say(.needsSetup, .appleSpeech).text == "Needs a language pack first")
        #expect(say(.unsupportedLanguage, .parakeetV3, "fa").text == "Doesn’t support \(LanguageNames.name("fa"))")
        #expect(say(.unsupportedDevice(reason: "Too little memory."), .parakeetV3).text == "Too little memory.")
        #expect(say(nil, .parakeetV3).text == "Checking")
    }

    @Test func appleSpeechAsksForALanguageUnlessTheDeviceCannotRunIt() {
        #expect(say(.ready, .appleSpeech, nil).text == "Choose a language first")
        #expect(say(.unsupportedDevice(reason: "No."), .appleSpeech, nil).text == "No.")
        #expect(say(.ready, .parakeetV3, nil).text == "Ready on this iPhone")
    }
}

@Suite @MainActor struct EngineChoiceTests {
    @Test func nothingIsChosenByDefault() async {
        let script = SettingsScript()
        let choice = makeChoice(script)
        await choice.load()
        #expect(choice.engines.count == 2)
        #expect(choice.chosen == nil)
        #expect(script.preferences.transcriptionEngine == nil)
        #expect(script.preferences.transcriptionLanguage == nil)
        #expect(script.preferences.transcriptionRequest == nil)
        #expect(choice.summary.contains("wait until you choose one"))
    }

    @Test func nothingIsPromisedBeforeTheEngineHasAnswered() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready)) { $0.transcriptionEngine = .parakeetV3 }
        let choice = makeChoice(script)
        #expect(!choice.summary.contains("are transcribed"))
        #expect(choice.summary.contains("Checking"))
        await choice.load()
        #expect(choice.summary == "New recordings are transcribed on this iPhone with Parakeet v3.")
    }

    @Test func choosingAnEngineLeadsToSetupAndDownloadsNothing() async {
        let script = SettingsScript()
        #expect(await makeChoice(script).choose(.parakeetV3) == .needsSetup)
        #expect(script.preferences.transcriptionEngine == .parakeetV3)
        #expect(await script.models.installCalls == 0)
    }

    @Test func appleSpeechIsNotChosenWithoutALanguage() async {
        let script = SettingsScript(speech: ScriptedSpeech(.ready))
        let choice = makeChoice(script)
        #expect(await choice.choose(.appleSpeech) == .needsLanguage)
        #expect(script.preferences.transcriptionEngine == nil)
        await choice.chooseLanguage("en-GB")
        #expect(await choice.choose(.appleSpeech) == .chosen)
        // And it cannot lose the language afterwards.
        await choice.chooseLanguage(nil)
        #expect(script.preferences.transcriptionLanguage == "en-GB")
        #expect(await script.speech.installCalls.isEmpty)
    }

    @Test func anEngineThatCannotWorkIsNotChosen() async {
        let script = SettingsScript(speech: ScriptedSpeech(isDeviceSupported: false)) { $0.transcriptionLanguage = "fa" }
        let choice = makeChoice(script)
        #expect(await choice.choose(.appleSpeech) == .unavailable)
        #expect(await choice.choose(.parakeetV3) == .unavailable)
        #expect(script.preferences.transcriptionEngine == nil)
    }

    @Test func persianIsAnsweredPlainly() async {
        let script = SettingsScript { $0.transcriptionLanguage = "fa" }
        let choice = makeChoice(script)
        await choice.load()
        let message = choice.unsupportedLanguageMessage
        #expect(message?.contains(LanguageNames.name("fa")) == true)
        #expect(message?.contains("Recordings are kept") == true)
        #expect(message?.contains("recordings can’t be moved between devices yet") == true)
        await choice.chooseLanguage("de")
        #expect(choice.unsupportedLanguageMessage == nil)
    }

    @Test func theDevicesLanguageCountsUntilOneIsChosen() async {
        let choice = makeChoice(SettingsScript(), deviceLanguages: ["fa-IR", "en-GB"])
        await choice.load()
        #expect(choice.unsupportedLanguage == "fa-IR")
    }

    @Test func aLanguageChangeKeepsTheEngineAndSaysItCannotWork() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready)) { $0.transcriptionEngine = .parakeetV3 }
        let choice = makeChoice(script)
        await choice.chooseLanguage("fa")
        #expect(script.preferences.transcriptionEngine == .parakeetV3)
        #expect(choice.summary.contains("can’t transcribe"))
    }

    @Test func languageListsHoldTheUnsupportedOnesToo() async {
        let choice = makeChoice(SettingsScript())
        let all = await choice.languages(for: nil)
        #expect(all.supported.contains("en-GB"))
        #expect(all.supported.contains("hr"))
        #expect(!all.supported.contains("en"))
        #expect(all.others.contains("fa"))
        #expect(await choice.languages(for: .appleSpeech).others.contains("hr"))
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
