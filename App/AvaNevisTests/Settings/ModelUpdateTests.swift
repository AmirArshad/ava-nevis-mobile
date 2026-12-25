import AVCore
import AVModels
import AVTranscription
import Foundation
import Testing
@testable import AvaNevis

/// An older set of files is installed and may no longer be used.
@Suite @MainActor struct ModelUpdateTests {
    private func makeModel(_ script: SettingsScript) -> ModelSetupModel {
        ModelSetupModel(services: script.services, dependencies: script.dependencies, preferences: script.preferences)
    }

    @Test func lookingStartsNoUpdateAndTheTapEndsReady() async {
        let script = SettingsScript(models: ScriptedModelStore(.updateRequired))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.presentation?.title == "Update required" })
        #expect(model.gate == .allowed)
        #expect(await script.models.installCalls == 0)
        await model.perform(.update)
        #expect(await eventually { model.state == .ready })
        #expect(model.presentation?.title == nil)
        #expect(await script.models.installCalls == 1)
        watching.cancel()
    }

    @Test(arguments: [
        (ModelSetupError.downloadFailed("the server answered 500"),
         "The download stopped: the server answered 500. What has arrived is kept. Try again to continue."),
        (.verificationFailed(file: "a"),
         "A downloaded file was damaged and has been deleted. Nothing was installed from it. Try again to download that file."),
        (.notEnoughStorage(neededBytes: 1_464_339_458, freeBytes: 640_000_000),
         "There is not enough free storage. \(ModelSetupPresentation.bytes(1_464_339_458)) is needed and \(ModelSetupPresentation.bytes(640_000_000)) is free."),
    ])
    func aFailedUpdateSaysWhyAndIsStillRequired(error: ModelSetupError, reason: String) async {
        let script = SettingsScript(models: ScriptedModelStore(.updateRequired))
        await script.models.script(install: [.verifying, .updateRequired], error: error)
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        await model.perform(.update)
        #expect(await eventually { model.presentation?.problem == reason })
        #expect(model.presentation?.title == "Update required")
        #expect(model.presentation?.actions == [.update, .remove])

        // A screen opened afterwards says it too.
        let reopened = makeModel(script)
        let watchingAgain = Task { await reopened.observe() }
        #expect(await eventually { reopened.presentation?.problem == reason })

        // A new attempt starts without the old reason.
        await script.models.script(install: [.updateRequired], error: .cancelled)
        await model.perform(.update)
        #expect(await eventually { model.state == .updateRequired })
        #expect(model.presentation?.problem == nil)
        watching.cancel()
        watchingAgain.cancel()
    }

    @Test func aCancelledUpdateShowsNoErrorAndCanContinue() async {
        let script = SettingsScript(models: ScriptedModelStore(.updateRequired))
        let running = ModelSetupState.downloading(receivedBytes: 5000, totalBytes: 632_169_729, fraction: 0.1)
        await script.models.script(install: [running], error: .cancelled)
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        await model.perform(.update)
        #expect(await eventually { model.state == running })
        await script.models.setDetails { $0.stagedBytes = 5000 }
        await model.perform(.cancel)
        #expect(await eventually { model.presentation?.actions == [.continueDownload, .remove] })
        #expect(model.presentation?.problem == nil && model.notice == nil)
        watching.cancel()
    }

    @Test func changingMobileDataRestartsARunningUpdateOnly() async {
        let script = SettingsScript(models: ScriptedModelStore(.updateRequired))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .updateRequired })
        await model.setMobileData(false)
        #expect(await script.models.installCalls == 0)

        await script.models.set(.waiting(.waitingForWiFi))
        #expect(await eventually { model.state == .waiting(.waitingForWiFi) })
        await model.setMobileData(true)
        #expect(await script.models.cancelCalls == 1)
        #expect(await script.models.installCalls == 1)
        #expect(await script.models.mobileDataAllowed == true)
        watching.cancel()
    }

    /// The catalogue's size is not the size of the older files.
    @Test func removingAnOldSetClaimsNoSize() async {
        for (state, namesSize) in [(ModelSetupState.updateRequired, false), (.ready, true)] {
            let model = makeModel(SettingsScript(models: ScriptedModelStore(state)))
            let watching = Task { await model.observe() }
            #expect(await eventually { model.state == state })
            #expect(model.removalMessage.contains(ModelSetupPresentation.bytes(632_169_729)) == namesSize)
            #expect(model.removalMessage.contains("Recordings and transcripts stay."))
            watching.cancel()
        }
    }

    @Test func noScreenSaysThatAnOldSetIsReady() async {
        let script = SettingsScript(models: ScriptedModelStore(.updateRequired)) { $0.transcriptionEngine = .parakeetV3 }
        let choice = EngineChoiceModel(
            transcription: script.services.transcription, preferences: script.preferences,
            deviceName: "iPhone", deviceLanguages: ["en-GB"]
        )
        await choice.load()
        #expect(choice.wording(for: .parakeetV3).text == "Needs a download first")
        #expect(choice.wording(for: .parakeetV3).tone == .neutral)
        #expect(choice.summary == "New recordings are saved and wait until Parakeet v3 is set up.")
        #expect(await choice.choose(.parakeetV3) == .needsSetup)

        let bench = RecordBench(engine: .parakeetV3)
        await bench.queue.set(await script.services.transcription.availability(of: .parakeetV3, language: nil))
        await bench.model.refreshPlan()
        #expect(bench.model.plan == .needsSetup(engine: "Parakeet v3"))

        let waiting = TranscriptionJobState.waiting(.needsModelSetup)
        #expect(TranscriptionOutcome.queued(engine: "Parakeet v3", state: waiting).text(device: "iPhone")
            == "Waiting to be transcribed. Set up Parakeet v3 in Settings first.")
        #expect(TranscriptState.needsSetup.note(hasTranscript: false)
            == "The engine you chose needs its model to be downloaded or updated before it can start.")
    }
}

/// The real store with the bundled catalogue, on folders of its own. Nothing
/// here opens a connection.
@Suite @MainActor struct CatalogueSizeTests {
    @Test(arguments: [false, true]) func theSizeBeforeADownloadAndAnUpdateIsTheCatalogues(hasOldSet: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directories = AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
        let catalogue = try ModelCatalogue.bundled()
        let pinned = try #require(catalogue[ModelCatalogue.parakeetV3])
        if hasOldSet { try installOldSet(of: pinned, in: directories) }

        let store = PinnedModelStore(directories: directories, catalogue: catalogue)
        let script = SettingsScript()
        let model = ModelSetupModel(
            setup: store, details: store, storage: script.storage, preferences: script.preferences, deviceName: "iPhone"
        )
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == (hasOldSet ? .updateRequired : .notInstalled) })
        watching.cancel()

        let bytes = try #require(model.facts?.downloadBytes)
        #expect("\(ModelSetupPresentation.bytes(bytes)) (\(ModelSetupPresentation.exactBytes(bytes)))" == "632.2 MB (632,169,729 bytes)")
        #expect(await store.consentFacts(for: pinned.id, deviceName: "iPhone")?.downloadSize == "632.2 MB (632,169,729 bytes)")
        #expect(model.details?.totalBytes == bytes)
        #expect(model.details?.neededBytes == 1_464_339_458)
        #expect(await store.details(of: pinned.id)?.neededBytes == model.details?.neededBytes)
        #expect(model.gate == .allowed)

        // The room that is missing is measured against the store's figure.
        await script.storage.setFree(1_464_339_457)
        await model.refresh()
        #expect(model.gate == .notEnoughStorage(needed: 1_464_339_458, free: 1_464_339_457))
    }

    /// A small whole set with a valid receipt that is not the pinned one.
    private func installOldSet(of model: PinnedModel, in directories: AppDirectories) throws {
        let folder = directories.models.appendingPathComponent("\(model.id.rawValue)/\(model.revision)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("vocab.json"))
        let hash = String(repeating: "0", count: 64)
        try Data("""
        {
          "files" : [ { "path" : "vocab.json", "sha256" : "\(hash)", "sizeBytes" : 3 } ],
          "installedAt" : "2026-12-01T10:00:00Z", "manifestDigest" : "\(hash)",
          "modelID" : "\(model.id.rawValue)", "revision" : "\(model.revision)", "schemaVersion" : 1, "variant" : "int8"
        }
        """.utf8).write(to: folder.appendingPathComponent("installed.json"))
    }
}

@Suite struct ParakeetEncoderChoiceTests {
    @Test func theBundledCatalogueGetsTheCorrectedEncoder() throws {
        let pinned = try ModelCatalogue.bundled()[ModelCatalogue.parakeetV3]
        #expect(try LiveServices.parakeetEncoder(forVariant: pinned?.variant) == .corrected)
    }

    @Test(arguments: ["int9", "", nil] as [String?]) func anUnknownVariantFailsAndIsNotReplaced(variant: String?) {
        #expect(throws: ModelCatalogueError.self) { try LiveServices.parakeetEncoder(forVariant: variant) }
    }
}
