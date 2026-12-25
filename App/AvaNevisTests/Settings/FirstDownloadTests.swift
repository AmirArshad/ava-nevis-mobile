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

    @Test func storageThatFilledUpMeanwhileBlocksTheDownloadAndTheChoice() async {
        let script = SettingsScript()
        let model = await model(script)
        #expect(model.gate == .allowed)
        await script.storage.setFree(1_000)
        await model.perform(.download) { script.preferences.transcriptionEngine = .parakeetV3 }
        #expect(await script.models.installCalls == 0)
        #expect(script.preferences.transcriptionEngine == nil)
        guard case .notEnoughStorage = model.gate else { Issue.record("no reason is shown"); return }
    }

    @Test func aDownloadThatStartsIsAChoiceEvenIfItFails() async {
        let script = SettingsScript()
        await script.models.script(install: [.failed(code: "MODEL_DOWNLOAD_FAILED", message: "No.")], error: .downloadFailed("No."))
        let model = await model(script)
        await model.perform(.download) { script.preferences.transcriptionEngine = .parakeetV3 }
        #expect(await script.models.installCalls == 1)
        #expect(script.preferences.transcriptionEngine == .parakeetV3)
    }

    @Test(arguments: [ModelSetupPresentation.Action.cancel, .checkFiles, .deletePartial])
    func otherActionsChooseNothing(_ action: ModelSetupPresentation.Action) async {
        let script = SettingsScript()
        await model(script).perform(action) { script.preferences.transcriptionEngine = .parakeetV3 }
        #expect(script.preferences.transcriptionEngine == nil)
    }
}
