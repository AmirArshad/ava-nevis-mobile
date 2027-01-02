import AVCore
import AVModels
import Foundation
import SwiftUI
import Testing
@testable import AvaNevis

/// Refuses every install, and counts how often a page looked at its pack from the start.
private actor BusySpeech: SpeechLanguageSetup {
    nonisolated let isDeviceSupported = true
    private(set) var looks = 0
    private let broadcaster = Broadcaster<ModelSetupState>()

    func descriptor(for language: String) -> ModelDescriptor? {
        looks += 1
        return ModelDescriptor(
            id: ModelID(rawValue: "apple-speech-\(language)"), name: "Apple Speech", purpose: "", kind: .systemAsset,
            downloadSize: nil, source: "Apple", revision: nil, license: nil, attribution: nil
        )
    }
    func stateStream(for language: String) -> AsyncStream<ModelSetupState> { broadcaster.stream(initial: .notInstalled) }
    func send(_ state: ModelSetupState) { broadcaster.send(state) }
    func install(language: String) async throws(ModelSetupError) { throw .busy }
    func cancel(language: String) {}
    func release(language: String) {}
}

/// Parakeet on its way, and how often the list of models was asked for: once by each who follows.
private actor ArrivingModels: ModelSetupService {
    private(set) var followers = 0
    private(set) var dropped = 0

    func models() -> [ModelDescriptor] { followers += 1; return [] }
    func state(of model: ModelID) -> ModelSetupState { .downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5) }
    func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> {
        let state = state(of: model)
        return AsyncStream { continuation in
            continuation.onTermination = { _ in Task { await self.drop() } }
            continuation.yield(state)
        }
    }
    private func drop() { dropped += 1 }
    func install(_ model: ModelID) async throws(ModelSetupError) {}
    func cancel(_ model: ModelID) {}
    func remove(_ model: ModelID) async throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) -> URL? { nil }
}

/// The cards of a page come and go while it follows one thing. The `.task` stands on the `Group`
/// around them: it has to start once, and go on when the first card is gone.
@Suite(.oneAtATimeOnScreen, .timeLimit(.minutes(3))) @MainActor struct CardFollowingTests {
    /// What the page drew.
    @MainActor private final class Drawn {
        var heights: [CGFloat] = []
        var asksForNotifications = false
    }

    private func page(_ drawn: Drawn, @ViewBuilder _ content: () -> some View) -> some View {
        let content = content()
        return ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.section) { content }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { drawn.heights.append($0) }
        }
    }

    /// It can always be asked, so that the system's own question never comes up.
    private func system(_ drawn: Drawn) -> RecordEnvironment {
        var system = RecordEnvironment.live
        system.canAskForNotifications = { await MainActor.run { drawn.asksForNotifications = true }; return true }
        return system
    }

    @Test func aBusyPackSaysSoUntilTheNextTap() async throws {
        let speech = BusySpeech(), drawn = Drawn()
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone")
        let hosted = try Hosted(page(drawn) { SpeechSetup(language: "en-GB", model: model) }, takesFocus: false)
        #expect(await eventually { model.presentation != nil && !drawn.heights.isEmpty })
        // The card is followed: a state that is sent arrives.
        await speech.send(.failed(code: "X", message: "No."))
        #expect(await eventually { model.state == .failed(code: "X", message: "No.") })
        #expect(await speech.looks == 1)

        let before = drawn.heights.count
        await model.perform(.tryAgain)
        #expect(model.notice == "Language pack is busy. Try again shortly.")
        #expect(await eventually { drawn.heights.count > before })
        await speech.send(.notInstalled)
        #expect(await eventually { model.state == .notInstalled })
        #expect(model.notice == "Language pack is busy. Try again shortly.")
        #expect(await speech.looks == 1)
        withExtendedLifetime(hosted) {}
    }

    /// A card that comes up over a model the page follows already.
    @Test func aBusyModelSaysSoUntilTheNextTap() async throws {
        let script = SettingsScript(), drawn = Drawn()
        await script.models.script(install: [.notInstalled], error: .busy)
        let model = ModelSetupModel(
            model: ModelCatalogue.parakeetV3, services: script.services, dependencies: script.dependencies, preferences: script.preferences
        )
        await model.load()
        let hosted = try Hosted(
            page(drawn) { SetupConsent(model: model) }
                .environment(script.preferences)
                .environment(script.services)
                .environment(script.dependencies),
            takesFocus: false
        )
        #expect(await eventually { !drawn.heights.isEmpty })
        let before = drawn.heights.count
        await model.perform(.download)
        #expect(model.notice == "Model is busy. Try again shortly.")
        #expect(await eventually { drawn.heights.count > before })
        await model.refresh()
        #expect(model.notice == "Model is busy. Try again shortly.")
        withExtendedLifetime(hosted) {}
    }

    @Test func theDownloadOfASavedTryOutIsFollowedOnce() async throws {
        let request = TranscriptionRequest(engine: .parakeetV3, language: nil)
        let library = LibraryDouble([sample("a", request: request)])
        let bench = RecordBench(engine: .parakeetV3, library: library)
        bench.preferences.tryOutRecording = RecordingID("a")
        let models = ArrivingModels(), script = SettingsScript(), drawn = Drawn()
        let services = AppServices(
            recorder: bench.recorder, library: library, transcription: bench.queue, models: models,
            audioDecoder: NoAudioDecoder(), directories: bench.services.directories
        )
        let texts = TextSetup(services: services, preferences: bench.preferences, speech: nil)
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        #expect(await eventually { texts.assets.progress(of: .parakeet) == 0.5 })
        let before = await models.followers

        let hosted = try Hosted(
            NavigationStack { TryOutStep() }
                .environment(bench.model)
                .environment(bench.preferences)
                .environment(services)
                .environment(script.dependencies)
                .environment(texts)
                .environment(\.scenePhase, .active)
                .environment(\.setupSystem, system(drawn)),
            takesFocus: false
        )
        // The last of the page's parts to come up, once the recording was read.
        #expect(await eventually { drawn.asksForNotifications })
        #expect(await eventually { await models.followers > before })
        #expect(await models.followers == before + 1)
        #expect(await models.dropped == 0)
        withExtendedLifetime(hosted) {}
    }

    /// Nothing is drawn before the recording is read, and it is read all the same.
    @Test func theWayToATryOutReadsItOnce() async throws {
        let library = LibraryDouble([sample("a")]), script = SettingsScript(), drawn = Drawn()
        let bench = RecordBench(library: library)
        let hosted = try Hosted(
            page(drawn) { TryOutLinkRow(id: RecordingID("a")) }
                .environment(bench.preferences)
                .environment(bench.services)
                .environment(script.dependencies)
                .environment(\.setupSystem, system(drawn)),
            takesFocus: false
        )
        #expect(await eventually(within: .seconds(20)) { drawn.heights.contains { $0 > 0 } })
        #expect(await library.readOne == [RecordingID("a")])
        withExtendedLifetime(hosted) {}
    }
}
