import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

/// The transcript the setup of the speakers was opened from gets its labels after the download.
@Suite @MainActor struct LabellingAfterSetupTests {
    private actor Service: SpeakerService {
        private(set) var calls: [String] = []
        /// What waits, and the setup it follows.
        private(set) var waiting: [RecordingID: ModelID?] = [:]
        func availability() -> SpeakerAvailability { .needsSetup }
        func start(_ id: RecordingID, _ request: SpeakerRequest) {
            calls.append("\(id.rawValue) \(request.isAfterSetup ? "after the setup" : "now")")
            waiting[id] = request.setupOf
        }
        func setAutomatic(_ isOn: Bool) {}
        func setModel(_ model: ModelID?) {}
        func cancel(_ id: RecordingID) { calls.append("cancel \(id.rawValue)") }
        func dropAfterSetup(of models: [ModelID]) {
            calls.append("drop")
            waiting = waiting.filter { entry in !models.contains { $0 == entry.value } }
        }
        func jobState(for id: RecordingID) -> SpeakerJobState? { nil }
        func jobStates() -> [RecordingID: SpeakerJobState] { [:] }
        func jobUpdates() -> AsyncStream<SpeakerJobUpdate> { AsyncStream { $0.finish() } }
    }

    private let community = ModelCatalogue.speakers, nemotron = ModelCatalogue.speakersNemotron
    private let a = RecordingID("a"), b = RecordingID("b")
    private let part = ModelSetupState.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)
    private let service = Service(), store = ScriptedModelStore(separate: [:])
    private let script: SettingsScript
    private var preferences: AppPreferences { script.preferences }

    init() { script = SettingsScript(models: store) }

    private func setup(_ id: ModelID, _ script: SettingsScript? = nil) async -> ModelSetupModel {
        let script = script ?? self.script
        let model = ModelSetupModel(model: id, services: script.services, dependencies: script.dependencies, preferences: script.preferences)
        model.speakerService = service
        await model.load()
        return model
    }

    @Test func theTranscriptIsAskedForWithTheDownload() async {
        await store.script(install: [.ready])
        await setup(nemotron).perform(.download, labelling: a)
        #expect(await service.calls == ["a after the setup"])
        #expect(preferences.speakerModel == nemotron)
    }

    @Test func fromSettingsNothingIsLabelled() async {
        await store.script(install: [.ready])
        await setup(nemotron).perform(.download)
        #expect(await service.calls.isEmpty)
    }

    /// Either of the two can be the one that fails.
    @Test(arguments: [false, true]) func aFailedDownloadDropsIt(communityIsHere: Bool) async {
        if communityIsHere { await store.set(.ready, of: community) }
        await store.script(install: [.failed(code: "X", message: "No.")], error: .downloadFailed("No."))
        await setup(nemotron).perform(.download, labelling: a)
        #expect(await service.calls == ["a after the setup", "drop"])
    }

    @Test func aCancelDropsIt() async {
        await store.setHoldsInstall(true)
        let model = await setup(nemotron)
        let download = Task { await model.perform(.download, labelling: a) }
        #expect(await eventually { await store.installed == [community] })
        #expect(await service.calls == ["a after the setup"])
        await model.perform(.cancel)
        await store.script(install: [.notInstalled], error: .cancelled)
        await store.setHoldsInstall(false)
        await download.value
        #expect(await service.calls.last == "drop")
    }

    /// The other transcript was sent to the installed model and has not had its turn yet.
    @Test func aCancelLeavesWhatWaitsForAnotherModel() async {
        await store.set(.ready, of: community)
        await store.setHoldsInstall(true)
        let model = await setup(nemotron)
        let download = Task { await model.perform(.download, labelling: a) }
        #expect(await eventually { await store.installed == [nemotron] })
        ModelChoices.useSpeakers(community, labelling: b, preferences, service)
        #expect(await eventually { await service.waiting == [a: nemotron, b: community] })
        await model.perform(.cancel)
        await store.script(install: [.notInstalled], error: .cancelled)
        await store.setHoldsInstall(false)
        await download.value
        #expect(await service.waiting == [b: community])
    }

    /// Nemotron 3 needs Community-1, and not the other way round.
    @Test func whatNeedsTheLostDownloadGoesWithIt() {
        #expect(SpeakerModels.needing(nemotron) == [nemotron])
        #expect(SpeakerModels.needing(community) == [community, nemotron])
    }

    @Test func withoutRoomForTheDownloadNothingIsPromised() async {
        let full = SettingsScript(models: store, storage: ScriptedStorage(free: 1_000))
        await setup(nemotron, full).perform(.download, labelling: a)
        #expect(await service.calls.isEmpty)
        #expect(await store.installed.isEmpty)
    }

    /// The first download failed, so only the second transcript is labelled.
    @Test func setUpFromOneTranscriptAfterTheOther() async {
        await store.script(install: [.failed(code: "X", message: "No.")], error: .downloadFailed("No."))
        await setup(nemotron).perform(.download, labelling: a)
        await store.script(install: [.ready])
        await setup(nemotron).perform(.tryAgain, labelling: b)
        #expect(await service.calls == ["a after the setup", "drop", "b after the setup"])
    }

    /// The second transcript waits like the first, and goes with the same download.
    @Test func aSecondTranscriptJoinsTheDownloadThatRuns() async {
        await store.set(.ready, of: community)
        await store.setHoldsInstall(true)
        let model = await setup(nemotron)
        let download = Task { await model.perform(.download, labelling: a) }
        #expect(await eventually { await store.installed == [nemotron] })
        ModelChoices.label(b, after: nemotron, preferences, service)
        #expect(await eventually { await service.waiting == [a: nemotron, b: nemotron] })
        #expect(preferences.wantedSpeakerModel == nemotron)
        await store.script(install: [.failed(code: "X", message: "No.")], error: .downloadFailed("No."))
        await store.setHoldsInstall(false)
        await download.value
        #expect(await service.waiting.isEmpty)
    }

    /// The download for a transcript runs, and one more is set up in Settings.
    @Test func anotherSetupMeanwhileLeavesIt() async {
        await store.set(.ready, of: community)
        await store.set(part, of: nemotron)
        await store.script(install: [.ready])
        await setup(community).perform(.download)
        #expect(await service.calls.isEmpty)
    }

    @Test func aModelThatIsHereLabelsAtOnce() async {
        ModelChoices.useSpeakers(community, labelling: a, preferences, service)
        #expect(preferences.speakerModel == community)
        #expect(await eventually { await service.calls == ["a after the setup"] })
    }

    // MARK: - Without a page

    private func following(_ body: () async -> Void) async {
        let following = Task { await ModelChoices.followSpeakerDownloads(service, preferences, models: store) }
        defer { following.cancel() }
        await body()
    }

    /// The app was closed during the download, which went on.
    @Test func theModelIsTakenOnceItIsThere() async {
        preferences.wantedSpeakerModel = nemotron
        await store.set(.ready, of: community)
        await store.set(part, of: nemotron)
        await following {
            await store.set(.ready, of: nemotron)
            #expect(await eventually { preferences.speakerModel == nemotron })
            #expect(await service.calls.isEmpty)
        }
    }

    @Test(arguments: [ModelSetupState.failed(code: "X", message: "No."), .notInstalled])
    func whatComesToNothingIsDroppedWithoutAPage(end: ModelSetupState) async {
        await store.set(.ready, of: community)
        await store.set(part, of: nemotron)
        await following {
            // The follower has to have seen it on its way.
            #expect(await eventually { await store.stateReads.contains(nemotron) })
            await service.start(a, SpeakerRequest(isAfterSetup: true, setupOf: nemotron))
            await service.start(b, SpeakerRequest(isAfterSetup: true, setupOf: community))
            await store.set(.verifying, of: nemotron)
            await store.set(end, of: nemotron)
            #expect(await eventually { await service.calls.last == "drop" })
            #expect(await service.waiting == [b: community])
        }
    }
}
