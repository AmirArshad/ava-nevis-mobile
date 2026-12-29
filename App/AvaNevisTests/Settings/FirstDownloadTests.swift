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
}
