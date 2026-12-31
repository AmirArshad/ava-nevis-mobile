import AVCore
import AVModels
import Foundation
import Observation
import SwiftUI
import Testing
@testable import AvaNevis

/// How often whoever read this would have to draw again. It reads anew after each change.
@MainActor
final class Redraws {
    private(set) var count = 0
    private let read: @MainActor () -> Void

    init(_ read: @escaping @MainActor () -> Void) {
        self.read = read
        watch()
    }

    private func watch() {
        withObservationTracking { read() } onChange: { [weak self] in
            // Everything here is written on the main actor.
            MainActor.assumeIsolated {
                self?.count += 1
                self?.watch()
            }
        }
    }
}

private let parakeet = ModelCatalogue.parakeetV3
private let community = ModelCatalogue.speakers
private let nemotron = ModelCatalogue.speakersNemotron

private func arriving(_ bytes: Int64, _ fraction: Double) -> ModelSetupState {
    .downloading(receivedBytes: bytes, totalBytes: 600_000_000, fraction: fraction)
}

/// The scripted store's facts, counting what is asked, and able to hold every later answer back.
private actor Details: ModelSetupDetailsProviding {
    private let store: ScriptedModelStore
    private(set) var factsReads = 0
    private(set) var progressReads = 0
    private var isHeld = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(_ store: ScriptedModelStore) { self.store = store }

    func hold() { isHeld = true }
    func release() { isHeld = false; held.forEach { $0.resume() }; held = [] }

    func facts(for model: ModelID, deviceName: String) async -> ModelFacts? {
        factsReads += 1
        if isHeld { await withCheckedContinuation { held.append($0) } }
        return await store.facts(for: model, deviceName: deviceName)
    }
    func progressDetails(of model: ModelID) async -> ModelProgressDetails? {
        progressReads += 1
        return await store.progressDetails(of: model)
    }
    func checkFiles(of model: ModelID) async throws(ModelSetupError) -> Bool { try await store.checkFiles(of: model) }
    func setMobileDataAllowed(_ allowed: Bool) async { await store.setMobileDataAllowed(allowed) }
    func deletePartial(of model: ModelID) async throws(ModelSetupError) { try await store.deletePartial(of: model) }
}

@MainActor
private func setupModel(
    _ id: ModelID, _ script: SettingsScript, details: (any ModelSetupDetailsProviding)? = nil
) -> ModelSetupModel {
    ModelSetupModel(
        model: id, setup: script.models, details: details ?? script.models, storage: script.storage,
        preferences: script.preferences, deviceName: "iPhone"
    )
}

@Suite @MainActor struct DownloadRedrawTests {
    @Test func theLanguagePagesAndRowsHearOfAWholePercentAndNotOfBytes() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let assets = AssetStates()
        let following = Task { await assets.follow([.parakeet], services: script.services, speech: script.speech) }
        defer { following.cancel() }
        await script.models.set(arriving(252_600_000, 0.421), of: parakeet)
        #expect(await eventually { assets.states[.parakeet] == arriving(252_600_000, 0.421) })
        let redraws = Redraws { _ = assets.states; _ = assets.partly }
        for step in 2...4 { await script.models.set(arriving(252_600_000 + Int64(step) * 100_000, 0.42 + Double(step) / 10_000), of: parakeet) }
        await script.models.set(arriving(258_000_000, 0.43), of: parakeet)
        #expect(await eventually { assets.progress(of: .parakeet) == 0.43 })
        #expect(redraws.count == 1)
        for (count, state) in [
            (2, ModelSetupState.waiting(.waitingForWiFi)), (3, .verifying),
            (4, .failed(code: "X", message: "No.")), (5, .failed(code: "X", message: "Still no.")), (6, .ready),
        ] {
            await script.models.set(state, of: parakeet)
            #expect(await eventually { assets.states[.parakeet] == state })
            #expect(redraws.count == count)
        }
    }

    /// Before anything is measured the words are without a number; the first one is news.
    @Test func theFirstMeasureIsHeardOfAlthoughItStillReadsZero() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let assets = AssetStates()
        let following = Task { await assets.follow([.parakeet], services: script.services, speech: script.speech) }
        defer { following.cancel() }
        await script.models.set(arriving(0, 0), of: parakeet)
        #expect(await eventually { assets.states[.parakeet] == arriving(0, 0) })
        await script.models.set(arriving(1_000_000, 0.001), of: parakeet)
        #expect(await eventually { assets.progress(of: .parakeet) == 0.001 })
    }

    @Test func theRowOfDownloadsIsDrawnByPercentAndItsSheetByByte() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let transfers = Transfers()
        let item = TransferItem.speech(.parakeet, language: "en-GB")
        let following = Task { await transfers.follow([item], services: script.services, speech: script.speech) }
        defer { following.cancel() }
        func row() -> TransferContent? { transfers.contents(device: "iPhone").first }
        func amounts() -> String? { transfers.contents(device: "iPhone", forSheet: true).first?.amounts }
        func amounts(_ bytes: Int64) -> String {
            "\(ModelSetupPresentation.bytes(bytes)) of \(ModelSetupPresentation.bytes(600_000_000))"
        }
        await script.models.set(arriving(100_000_000, 0.1666), of: parakeet)
        #expect(await eventually { row()?.fraction == 0.1666 })
        let redraws = Redraws { _ = transfers.contents(device: "iPhone") }
        await script.models.set(arriving(100_200_000, 0.167), of: parakeet)
        await script.models.set(arriving(100_400_000, 0.1673), of: parakeet)
        #expect(await eventually { amounts() == amounts(100_400_000) })
        #expect(redraws.count == 0)
        await script.models.set(arriving(108_000_000, 0.18), of: parakeet)
        #expect(await eventually { row()?.fraction == 0.18 })
        #expect(redraws.count == 1)
        await script.models.set(.verifying, of: parakeet)
        #expect(await eventually { row()?.fraction == nil })
        #expect(redraws.count == 2)
    }

    @Test func libraryIsNotDrawnAgainForAStepOfTheRowItHolds() {
        var job = ScriptedWorkQueue.Scene.running
        job.state = .running(fraction: 0.1)
        let model = queueModelDouble(WorkSnapshot(jobs: [job]))
        let redraws = Redraws { _ = model.hasRow }
        for fraction in [0.2, 0.3, 0.4] {
            job.state = .running(fraction: fraction)
            model.apply(WorkSnapshot(jobs: [job]))
        }
        #expect(model.hasRow && redraws.count == 0)
        model.apply(WorkSnapshot())
        #expect(!model.hasRow && redraws.count == 1)
    }

    @Test func communityReadsAgainForANewStageOfNemotronAndNotForItsBytes() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [community: .ready]))
        let details = Details(script.models)
        let model = setupModel(community, script, details: details)
        let watching = Task { await model.observe() }
        defer { watching.cancel() }
        #expect(await eventually { model.state == .ready && model.removal.blocked == nil })
        await script.models.set(arriving(1, 0.01), of: nemotron)
        #expect(await eventually { model.removal.blocked != nil })
        let reads = await details.progressReads
        for step in 2...20 { await script.models.set(arriving(Int64(step), Double(step) / 100), of: nemotron) }
        // Told last, so that every tick before it has been heard.
        await script.models.set(.notInstalled, of: nemotron)
        #expect(await eventually { model.removal.blocked == nil })
        #expect(await details.progressReads == reads + 1)
    }
}

@Suite @MainActor struct DownloadTapTests {
    @Test func aDownloadTapDoesNotAskWhetherTheModelMayBeRemoved() async {
        let script = SettingsScript()
        let model = setupModel(ModelCatalogue.summaryGemma, script)
        var asked = 0
        model.isAppleAvailable = { asked += 1; return true }
        await model.load()
        #expect(asked == 1)
        await model.perform(.download)
        #expect(asked == 1)
        #expect(await script.models.installCalls == 1)
    }

    @Test func theFreeSpaceIsStillReadAtTheTap() async {
        let script = SettingsScript()
        let model = setupModel(ModelCatalogue.summaryGemma, script)
        await model.load()
        #expect(model.gate == .allowed)
        await script.storage.setFree(1)
        await model.perform(.download)
        #expect(model.freeBytes == 1)
        #expect(await script.models.installCalls == 0)
    }

    @Test func aPairAsksOnceForItsOwnFiles() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let model = setupModel(nemotron, script)
        await model.load()
        let before = await script.models.stateReads.count { $0 == nemotron }
        await model.refresh()
        #expect(await script.models.stateReads.count { $0 == nemotron } == before + 1)
    }
}

/// A consent that is handed what the page already knows.
@Suite(.oneAtATimeOnScreen) @MainActor struct ReadyConsentTests {
    @Test func theButtonIsThereWhileTheFactsAreReadAgain() async throws {
        let script = SettingsScript()
        let details = Details(script.models)
        let model = setupModel(parakeet, script, details: details)
        await model.load()
        await details.hold()
        let footer = SetupDownload()
        let view = SetupConsent(model: model)
            .environment(footer)
            .environment(script.preferences)
            .environment(script.services)
            .environment(script.dependencies)
        let hosted = try Hosted(view, takesFocus: false)
        #expect(await eventually(within: .seconds(20)) { footer.action != nil })
        // And it is read again, so that the free space is that of now.
        #expect(await eventually(within: .seconds(20)) { await details.factsReads > 1 })
        await details.release()
        _ = hosted
    }

    @Test func aPackThatWasReadBeforeItsCardStaysWhileTheCardFollowsIt() async {
        let speech = ScriptedSpeech()
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone")
        await model.load("de-DE")
        #expect(model.presentation != nil && model.hasLoaded)
        let gone = Redraws { #expect(model.presentation != nil) }
        let watching = Task { await model.observe("de-DE") }
        defer { watching.cancel() }
        await speech.set(.ready)
        #expect(await eventually { model.state == .ready })
        _ = gone
    }
}

@Suite @MainActor struct SetupFactsTests {
    @Test func whereThereIsARecordingAChangedOneReadsNothing() async {
        let library = LibraryDouble([sample("a", title: "Garden")])
        let facts = SetupFacts()
        let following = Task { await facts.followLibrary(library) }
        defer { following.cancel() }
        await library.send(.reloaded)
        #expect(await eventually { facts.hasRecordings == true })
        let reads = await library.listReads
        await library.send(.updated(RecordingID("a")))
        await library.send(.recentlyDeletedChanged)
        await library.send(.added(RecordingID("b")))
        await library.set(items: [])
        await library.send(.deleted(RecordingID("a")))
        #expect(await eventually { facts.hasRecordings == false })
        #expect(await library.listReads == reads + 1)
        await library.set(items: [sample("b", title: "Kitchen")])
        await library.send(.added(RecordingID("b")))
        #expect(await eventually { facts.hasRecordings == true })
    }

    /// The last one is gone, and that could not be read. The next change is a reason to read again.
    @Test func afterAReadThatFailedAnyChangeReadsAgain() async {
        let library = LibraryDouble([sample("a", title: "Garden")])
        let facts = SetupFacts()
        let following = Task { await facts.followLibrary(library) }
        defer { following.cancel() }
        await library.send(.reloaded)
        #expect(await eventually { facts.hasRecordings == true })
        let reads = await library.listReads
        await library.set(items: [])
        await library.set(failure: .notInRecentlyDeleted(DeletedRecordingID("a")))
        await library.send(.deleted(RecordingID("a")))
        while await library.listReads == reads { await Task.yield() }
        await library.set(failure: nil)
        await library.send(.recentlyDeletedChanged)
        #expect(await eventually { facts.hasRecordings == false })
    }
}
