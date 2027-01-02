import AVCore
import Foundation
import Testing
@testable import AvaNevis

/// The first launch remembers Parakeet as the engine through `willDownload`.
@Suite @MainActor struct FirstDownloadTests {
    private func model(_ script: SettingsScript) async -> ModelSetupModel {
        let model = ModelSetupModel(services: script.services, dependencies: script.dependencies, preferences: script.preferences)
        await model.refresh()
        return model
    }

    @Test func storageThatFilledUpMeanwhileBlocksTheDownload() async {
        var agreed = false
        let script = SettingsScript()
        let model = await model(script)
        #expect(model.gate == .allowed)
        await script.storage.setFree(1_000)
        await model.perform(.download) { agreed = true }
        #expect(await script.models.installCalls == 0)
        #expect(!agreed)
        guard case .notEnoughStorage = model.gate else { Issue.record("no reason is shown"); return }
    }

    @Test func aDownloadThatStartsIsAgreedToEvenIfItFails() async {
        var agreed = false
        let script = SettingsScript()
        await script.models.script(install: [.failed(code: "MODEL_DOWNLOAD_FAILED", message: "No.")], error: .downloadFailed("No."))
        let model = await model(script)
        await model.perform(.download) { agreed = true }
        #expect(await script.models.installCalls == 1)
        #expect(agreed)
    }

    @Test(arguments: [ModelSetupPresentation.Action.cancel, .checkFiles, .deletePartial])
    func otherActionsDownloadNothing(_ action: ModelSetupPresentation.Action) async {
        var agreed = false
        let script = SettingsScript()
        await model(script).perform(action) { agreed = true }
        #expect(!agreed)
    }

    // MARK: Apple's language pack

    private func pack(_ speech: HeldSpeech, _ language: String = "en-GB") async -> SpeechLanguageModel {
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone")
        await model.load(language)
        return model
    }

    @Test func aPackIsAgreedToBeforeItHasArrivedAndNotWhileAnotherPageAsksForIt() async {
        let speech = HeldSpeech()
        let first = await pack(speech)
        let second = await pack(speech)
        let agreed = Count()
        let refused = Count()
        let installing = Task { await first.perform(.download) { agreed.value += 1 } }
        #expect(await eventually { await speech.installCalls == 1 })
        #expect(agreed.value == 1, "while the download runs")

        await second.perform(.download) { refused.value += 1 }
        #expect(refused.value == 0)
        #expect(second.notice == "Language pack is busy. Try again shortly.")
        #expect(await speech.installCalls == 1)

        await speech.finish()
        await installing.value
        #expect(agreed.value == 1)
        // Once it is over, the pack can be asked for again.
        await second.perform(.tryAgain) { refused.value += 1 }
        #expect(refused.value == 1)
        #expect(second.notice == nil)
    }

    @Test func nothingIsAgreedToWithoutADownload() async {
        let speech = HeldSpeech()
        await speech.finish()
        let agreed = Count()
        await pack(speech, "fa").perform(.download) { agreed.value += 1 }
        let english = await pack(speech)
        await english.perform(.cancel) { agreed.value += 1 }
        await english.perform(.release) { agreed.value += 1 }
        #expect(agreed.value == 0)
        #expect(await speech.installCalls == 0)
    }
}

@MainActor private final class Count { var value = 0 }

/// Has English only, keeps an install until `finish` and, as the system, refuses a second one meanwhile.
private actor HeldSpeech: SpeechLanguageSetup {
    nonisolated let isDeviceSupported = true
    private(set) var installCalls = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func finish() {
        isOpen = true
        held.forEach { $0.resume() }
        held = []
    }

    func descriptor(for language: String) -> ModelDescriptor? {
        guard language == "en-GB" else { return nil }
        return ModelDescriptor(
            id: ModelID(rawValue: "apple-speech-en-GB"), name: "Apple Speech", purpose: "", kind: .systemAsset,
            downloadSize: nil, source: "Apple", revision: nil, license: nil, attribution: nil
        )
    }

    func stateStream(for language: String) -> AsyncStream<ModelSetupState> {
        AsyncStream { $0.yield(.notInstalled); $0.finish() }
    }

    func install(language: String) async throws(ModelSetupError) {
        installCalls += 1
        if isOpen { return }
        guard held.isEmpty else { throw .busy }
        await withCheckedContinuation { held.append($0) }
    }

    func cancel(language: String) {}
    func release(language: String) {}
}
