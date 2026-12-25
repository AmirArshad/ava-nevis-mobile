import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

/// Lets other tasks run until `condition` holds.
@MainActor
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@MainActor
private func makeModel(_ script: SettingsScript, isInUse: Bool = false) -> ModelSetupModel {
    ModelSetupModel(
        setup: script.models, details: script.models, storage: script.storage,
        preferences: script.preferences, deviceName: "iPhone", isInUse: { isInUse }
    )
}

private let total: Int64 = 483_105_645

@Suite @MainActor struct DownloadGateTests {
    private let facts = ModelFacts(
        name: "Model", purpose: "Purpose", downloadBytes: 100, sourceHost: "host", repository: "repo",
        revision: "abc", license: "licence", attribution: ""
    )
    private let details = ModelProgressDetails(
        stagedBytes: 0, totalBytes: 100, neededBytes: 300, installedRevision: nil, updateAvailable: false
    )

    @Test func everyFactMustBeThere() {
        #expect(DownloadGate(facts: facts, details: details, freeBytes: 300) == .allowed)
        #expect(DownloadGate(facts: nil, details: details, freeBytes: 300) == .factsMissing)
        #expect(DownloadGate(facts: facts, details: nil, freeBytes: 300) == .factsMissing)
        for keyPath in [\ModelFacts.name, \.purpose, \.sourceHost, \.repository, \.revision, \.license] {
            var incomplete = facts
            incomplete[keyPath: keyPath] = ""
            #expect(DownloadGate(facts: incomplete, details: details, freeBytes: 300) == .factsMissing)
        }
    }

    @Test(arguments: [nil, 0, -1] as [Int64?]) func aMissingSizeBlocks(bytes: Int64?) {
        var unknown = facts
        unknown.downloadBytes = bytes
        #expect(DownloadGate(facts: unknown, details: details, freeBytes: 300) == .factsMissing)
    }

    @Test func tooLittleStorageBlocksAndUnknownStorageDoesNot() {
        #expect(DownloadGate(facts: facts, details: details, freeBytes: 299) == .notEnoughStorage(needed: 300, free: 299))
        #expect(DownloadGate(facts: facts, details: details, freeBytes: nil) == .allowed)
    }
}

@Suite @MainActor struct ModelSetupPresentationTests {
    private func details(staged: Int64 = 0, update: Bool = false) -> ModelProgressDetails {
        ModelProgressDetails(stagedBytes: staged, totalBytes: total, neededBytes: 1, installedRevision: nil, updateAvailable: update)
    }

    private func show(_ state: ModelSetupState, staged: Int64 = 0, update: Bool = false) -> ModelSetupPresentation {
        ModelSetupPresentation(state: state, details: details(staged: staged, update: update), deviceName: "iPhone")
    }

    @Test func everyStateOffersItsActions() {
        #expect(show(.notInstalled).actions == [.download])
        #expect(show(.notInstalled, staged: 5).actions == [.continueDownload, .deletePartial])
        #expect(show(.waiting(.waitingForWiFi)).actions == [.cancel])
        #expect(show(.waiting(.waitingForConnection)).actions == [.cancel])
        #expect(show(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)).actions == [.cancel])
        #expect(show(.verifying).actions.isEmpty)
        #expect(show(.preparing).actions.isEmpty)
        #expect(show(.ready).actions == [.checkFiles, .remove])
        #expect(show(.ready, update: true).actions == [.update, .checkFiles, .remove])
        #expect(show(.ready, staged: 5, update: true).actions == [.continueDownload, .checkFiles, .remove])
        #expect(show(.removing).actions.isEmpty)
        #expect(show(.failed(code: "MODEL_DOWNLOAD_FAILED", message: "x")).actions == [.tryAgain])
        #expect(show(.failed(code: "MODEL_DOWNLOAD_FAILED", message: "x"), staged: 5).actions == [.tryAgain, .deletePartial])
        #expect(show(.failed(code: "MODEL_REMOVE_FAILED", message: "x")).actions == [.tryRemovingAgain])
    }

    @Test func theRowNamesTheState() {
        #expect(show(.notInstalled).row == nil)
        for state: ModelSetupState in [
            .waiting(.waitingForWiFi), .downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5),
            .verifying, .preparing, .ready, .removing, .failed(code: "A", message: "b"),
        ] { #expect(show(state).row == state) }
    }

    /// Whatever starts a download stands under the facts.
    @Test func theFactsAreShownWithEveryDownloadButton() {
        for shown in [show(.notInstalled), show(.notInstalled, staged: 5), show(.ready, update: true),
                      show(.failed(code: "A", message: "b"))] { #expect(shown.showsFacts) }
        for shown in [show(.ready), show(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)),
                      show(.failed(code: "MODEL_REMOVE_FAILED", message: "b"))] { #expect(!shown.showsFacts) }
    }

    @Test func partlyDownloadedSaysHowMuchIsHere() {
        let shown = show(.notInstalled, staged: 187_400_000)
        #expect(shown.title == "Partly downloaded")
        #expect(shown.notes.first == "\(ModelSetupPresentation.bytes(187_400_000)) of \(ModelSetupPresentation.bytes(total)) are already on this iPhone.")
    }

    @Test func aRunningDownloadSaysBytesAndThatItNeedsTheApp() {
        let notes = show(.downloading(receivedBytes: 1_000_000, totalBytes: total, fraction: 0)).notes
        #expect(notes.first == "\(ModelSetupPresentation.bytes(1_000_000)) of \(ModelSetupPresentation.bytes(total))")
        #expect(notes.contains { $0.contains("only while AvaNevis is open") })
    }

    @Test func theTwoWaitsAreWordedDifferently() {
        #expect(show(.waiting(.waitingForWiFi)).notes.first?.contains("Wi-Fi") == true)
        #expect(show(.waiting(.waitingForConnection)).notes.first?.contains("is connected") == true)
    }

    @Test func theFirstLoadIsAnnouncedAsSlow() {
        #expect(show(.preparing).notes.first?.contains("over a minute") == true)
    }
}

@Suite @MainActor struct ModelSetupFlowTests {
    @Test func lookingNeverStartsADownload() async {
        let script = SettingsScript(models: ScriptedModelStore(staged: 1000))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .notInstalled })
        #expect(model.presentation?.title == "Partly downloaded")
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func downloadStartsOnTapAndEndsReady() async {
        let script = SettingsScript()
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        await model.perform(.download)
        #expect(await eventually { model.state == .ready })
        #expect(await script.models.installCalls == 1)
        #expect(await script.models.mobileDataAllowed == false)
        watching.cancel()
    }

    @Test func aModelWithoutASizeIsNeverDownloaded() async {
        let script = SettingsScript()
        await script.models.setFacts { $0.downloadBytes = nil }
        let model = makeModel(script)
        await model.perform(.download)
        #expect(model.gate == .factsMissing)
        #expect(await script.models.installCalls == 0)
    }

    @Test func tooLittleStorageStopsTheTapAndRoomLetsItThrough() async {
        let script = SettingsScript(storage: ScriptedStorage(free: 1000))
        let model = makeModel(script)
        await model.perform(.download)
        #expect(await script.models.installCalls == 0)
        guard case .notEnoughStorage(_, free: 1000) = model.gate else { Issue.record("\(model.gate)"); return }
        await script.storage.setFree(5_000_000_000)
        await model.perform(.download)
        #expect(await script.models.installCalls == 1)
    }

    @Test func cancelKeepsThePartAndOffersToContinue() async {
        let running = ModelSetupState.downloading(receivedBytes: 5000, totalBytes: total, fraction: 0.1)
        let script = SettingsScript(models: ScriptedModelStore(running))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == running })
        await script.models.setDetails { $0.stagedBytes = 5000 }
        await model.perform(.cancel)
        #expect(await eventually { model.presentation?.actions == [.continueDownload, .deletePartial] })
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func aFailureShowsItsReasonAndCanBeTriedAgain() async {
        let failure = ModelSetupState.failed(code: "MODEL_DOWNLOAD_FAILED", message: "The source could not be reached.")
        let script = SettingsScript()
        await script.models.script(install: [failure], error: .downloadFailed("x"))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        await model.perform(.download)
        #expect(await eventually { model.presentation?.row == failure })
        await script.models.script(install: [.ready])
        await model.perform(.tryAgain)
        #expect(await eventually { model.state == .ready })
        watching.cancel()
    }

    @Test func allowingMobileDataRestartsAWaitingDownload() async {
        let script = SettingsScript(models: ScriptedModelStore(.waiting(.waitingForWiFi)))
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .waiting(.waitingForWiFi) })
        await model.setMobileData(true)
        #expect(script.preferences.allowCellularModelDownloads)
        #expect(await script.models.mobileDataAllowed == true)
        #expect(await script.models.cancelCalls == 1)
        #expect(await script.models.installCalls == 1)
        watching.cancel()
    }

    @Test func changingMobileDataWithoutADownloadStartsNone() async {
        let script = SettingsScript()
        let model = makeModel(script)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == .notInstalled })
        await model.setMobileData(true)
        #expect(await script.models.installCalls == 0)
        watching.cancel()
    }

    @Test func aModelInUseIsNotRemoved() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        let busy = makeModel(script, isInUse: true)
        await busy.perform(.remove)
        #expect(await script.models.removeCalls == 0)
        #expect(busy.notice != nil)
        await makeModel(script).perform(.remove)
        #expect(await script.models.removeCalls == 1)
    }

    @Test func aBusyStoreIsSaidInWords() async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        await script.models.setRemoveError(.busy)
        let model = makeModel(script)
        await model.perform(.remove)
        #expect(model.notice?.contains("busy") == true)
    }

    @Test func checkingFilesReportsBack() async {
        let model = makeModel(SettingsScript(models: ScriptedModelStore(.ready)))
        await model.perform(.checkFiles)
        #expect(model.notice == "Every file is as it should be.")
    }

    /// The conformance of the real store, which reads its catalogue and folders
    /// and opens no connection for this.
    @Test func theRealStoreAnswersWithCompleteFacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PinnedModelStore(
            directories: AppDirectories(root: root, exports: root.appendingPathComponent("Exports")),
            catalogue: try ModelCatalogue.bundled()
        )
        let facts = await store.facts(for: ModelCatalogue.parakeetV3, deviceName: "iPhone")
        let details = await store.progressDetails(of: ModelCatalogue.parakeetV3)
        #expect(facts?.downloadBytes == total)
        #expect(DownloadGate(facts: facts, details: details, freeBytes: nil) == .allowed)
    }
}
