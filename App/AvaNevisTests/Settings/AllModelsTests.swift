import AVCore
import AVModels
import Foundation
import Observation
import Testing
@testable import AvaNevis

/// The scripted packs, except that one says nothing until it is told to.
private actor SlowSpeech: SpeechLanguageSetup {
    nonisolated let isDeviceSupported = true
    private let others = ScriptedSpeech()
    private let slow: String
    private var held: AsyncStream<ModelSetupState>.Continuation?
    var isAsked: Bool { held != nil }

    init(slow: String) { self.slow = slow }

    func descriptor(for language: String) async -> ModelDescriptor? { await others.descriptor(for: language) }
    func stateStream(for language: String) async -> AsyncStream<ModelSetupState> {
        guard language == slow else { return await others.stateStream(for: language) }
        let (stream, continuation) = AsyncStream.makeStream(of: ModelSetupState.self)
        held = continuation
        return stream
    }
    func answer(_ state: ModelSetupState) { held?.yield(state) }
    func install(language: String) async throws(ModelSetupError) {}
    func cancel(language: String) {}
    func release(language: String) {}
}

@Suite @MainActor struct AllModelsTests {
    private let table = EngineTable(apple: ["de-DE", "en-GB", "en-US", "ja-JP"])
    private let persian = TinyASRLanguage.entry(for: "fa")?.model ?? ModelCatalogue.parakeetV3

    private func entries(used: [String] = [], speech: ScriptedSpeech = ScriptedSpeech()) async -> [ModelEntry] {
        await AllModels.entries(table: table, packs: used, speech: speech)
    }

    @Test func everyModelStandsOnce() async {
        let all = await entries(used: ["de-DE", "ja-JP"])
        #expect(all.filter { $0.asset == .parakeet }.count == 1)
        let tiny = all.filter { $0.engine == .tinyASR }
        #expect(tiny.count == Set(TinyASRLanguage.offered.map(\.model)).count)
        #expect(Set(tiny.map(\.asset)).count == tiny.count)
        #expect(all.filter { $0.engine == .appleSpeech }.map(\.asset).count == 4)
    }

    @Test func aPackFromBeforeIsListedAndAPhoneWithoutAppleSpeechHasNone() async {
        let speech = ScriptedSpeech()
        let claimed = await entries(used: ["fr-FR"], speech: speech)
        #expect(claimed.contains { $0.asset == .appleSpeech("fr-FR") })
        let without = await entries(speech: ScriptedSpeech(isDeviceSupported: false))
        #expect(!without.contains { $0.engine == .appleSpeech })
    }

    @Test func aSharedFileIsNamedByItsLanguagesInOrder() async throws {
        let model = try #require(TinyASRLanguage.entry(for: "tr")).model
        let entry = try #require(await entries().first { $0.asset == .tinyASR(model) })
        let names = [LanguageNames.name("tr"), LanguageNames.name("az")].sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        #expect(entry.name == names.formatted(.list(type: .and)))
    }

    @Test func theSearchFindsModelsByNameAndByLanguage() async {
        let all = await entries()
        func found(_ text: String) -> [ModelEntry] {
            AllModels.sections(all, search: text, onlyOnDevice: false, states: [:]).flatMap(\.entries)
        }
        #expect(found("parakeet").map(\.asset) == [.parakeet])
        #expect(found(LanguageNames.name("fa")).map(\.asset) == [.tinyASR(persian)])
        let german = found(LanguageNames.name("de"))
        #expect(german.contains { $0.asset == .parakeet } && german.contains { $0.asset == .appleSpeech("de-DE") })
        #expect(found("tinyasr").allSatisfy { $0.engine == .tinyASR } && !found("tinyasr").isEmpty)
        #expect(found("qqqq").isEmpty)
    }

    @Test func theSectionsAreParakeetAppleAndTinyASRAndOnDeviceKeepsOnlyWhatIsThere() async {
        let all = await entries()
        #expect(AllModels.sections(all, search: "", onlyOnDevice: false, states: [:]).map(\.engine) == [.parakeetV3, .appleSpeech, .tinyASR])
        let states: [SpeechAsset: ModelSetupState] = [
            .parakeet: .notInstalled, .tinyASR(persian): .updateRequired, .appleSpeech("de-DE"): .ready,
        ]
        let there = AllModels.sections(all, search: "", onlyOnDevice: true, states: states)
        #expect(there.map(\.engine) == [.appleSpeech, .tinyASR])
        #expect(there.flatMap(\.entries).map(\.asset) == [.appleSpeech("de-DE"), .tinyASR(persian)])
    }

    @Test func aModelSaysWhichChosenLanguagesUseIt() async throws {
        var settings = LanguageSettings()
        for language in ["fa", "de"] { settings.add(language) }
        let all = await entries(used: ["de"])
        let parakeet = try #require(all.first { $0.asset == .parakeet })
        #expect(AllModels.users(of: parakeet, settings: settings, table: table) == ["de"])
        settings.choose(.appleSpeech, for: "de", table: table)
        #expect(AllModels.users(of: parakeet, settings: settings, table: table).isEmpty)
        // `de` and `de-DE` are one pack.
        let pack = try #require(all.first { $0.engine == .appleSpeech && $0.languages.contains("de") })
        #expect(AllModels.users(of: pack, settings: settings, table: table) == ["de"])
    }

    @Test func aRowSaysItsSizeAndWhyOneWouldTakeIt() async throws {
        let all = await entries()
        let parakeet = try #require(all.first { $0.asset == .parakeet })
        #expect(AllModels.detail(parakeet.engine, bytes: 500_000_000) == "\(ImportWording.size(500_000_000)) · Covers 25 languages")
        #expect(AllModels.detail(.appleSpeech, bytes: nil) == "Size unavailable · Updated by the system")
        #expect(AllModels.detail(.tinyASR, bytes: 1_000_000) == "\(ImportWording.size(1_000_000)) · Small, for a few languages")
        // In the long lists the section says it once.
        #expect(AllModels.rowDetail(.tinyASR, bytes: 1_000_000) == ImportWording.size(1_000_000) && AllModels.about(.tinyASR) != nil)
        #expect(AllModels.rowDetail(.appleSpeech, bytes: nil) == nil && AllModels.about(.appleSpeech) != nil)
        #expect(AllModels.rowDetail(.parakeetV3, bytes: 1) == AllModels.detail(.parakeetV3, bytes: 1))
    }

    @Test func theStatesAreAskedForOncePerPageAndAPartOfADownloadIsNoticed() async {
        let store = ScriptedModelStore(separate: [:])
        await store.set(staged: 1_000, of: persian)
        let script = SettingsScript(models: store)
        let model = AllModelsModel()
        model.start(services: script.services, dependencies: script.dependencies, preferences: script.preferences)
        #expect(await eventually { model.assets.states[.tinyASR(persian)] == .notInstalled })
        #expect(await eventually { model.assets.partly.contains(.tinyASR(persian)) })
        let entries = model.entries
        // The part is deleted on the model's page; the state stays what it was.
        try? await store.deletePartial(of: persian)
        model.start(services: script.services, dependencies: script.dependencies, preferences: script.preferences)
        #expect(await eventually { !model.assets.partly.contains(.tinyASR(persian)) })
        #expect(model.entries == entries)
    }

    @Test func applesPacksAppearWhenTheSystemNamesThemLater() async {
        let script = SettingsScript()
        let model = AllModelsModel()
        let transcription = script.services.transcription as? ScriptedTranscription
        await transcription?.setAppleLanguages([])
        func start() { model.start(services: script.services, dependencies: script.dependencies, preferences: script.preferences) }
        start()
        #expect(await eventually { !model.entries.isEmpty })
        #expect(!model.entries.contains { $0.engine == .appleSpeech })
        await transcription?.setAppleLanguages(nil)
        await script.preferences.readSystemLanguages(script.services.transcription)
        start()
        #expect(await eventually { model.entries.contains { $0.engine == .appleSpeech } })
    }

    @Test func theFirstStatesOfTheListArriveInOneWrite() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        // It waits for every one of them.
        let model = AllModelsModel(patience: { try await Task.sleep(for: .seconds(3_600)) })
        let redraws = Redraws { _ = model.assets.states }
        model.start(services: script.services, dependencies: script.dependencies, preferences: script.preferences)
        #expect(await eventually { !model.entries.isEmpty && model.assets.states.count == model.entries.count })
        #expect(redraws.count == 1)
        // Afterwards each change is one write.
        await script.models.set(.verifying, of: persian)
        #expect(await eventually { model.assets.states[.tinyASR(persian)] == .verifying })
        #expect(redraws.count == 2)
    }

    @Test func aStateThatIsSlowToArriveDoesNotHoldBackTheOthers() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let speech = SlowSpeech(slow: "de-DE")
        let dependencies = SettingsDependencies(
            modelDetails: script.models, speech: speech, backup: script.backup, storage: script.storage,
            appLock: script.dependencies.appLock
        )
        let (patience, isOver) = AsyncStream.makeStream(of: Void.self)
        let model = AllModelsModel(patience: { for await _ in patience {} })
        model.start(services: script.services, dependencies: dependencies, preferences: script.preferences)
        #expect(await eventually { await speech.isAsked })
        #expect(model.assets.states.isEmpty)
        // Every model is listed without its state, and none of them is said to be missing.
        #expect(model.knowsWhenNoneIsThere)
        model.onlyOnDevice = true
        #expect(!model.knowsWhenNoneIsThere)
        isOver.finish()
        #expect(await eventually { model.assets.states.count == model.entries.count - 1 })
        #expect(model.assets.states[.appleSpeech("de-DE")] == nil)
        // The one that is still missing can be the one that is there.
        #expect(!model.knowsWhenNoneIsThere)
        await speech.answer(.ready)
        #expect(await eventually { model.assets.states[.appleSpeech("de-DE")] == .ready })
        #expect(model.knowsWhenNoneIsThere)
    }

    /// The first look can be the one that learns the system's languages, which the page hears of.
    @Test func thePageThatLearnsTheSystemsLanguagesLoadsOnce() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        #expect(script.preferences.table.apple == nil)
        let model = AllModelsModel()
        func start() { model.start(services: script.services, dependencies: script.dependencies, preferences: script.preferences) }
        // As the page does, on appearing and at each change of the system's list.
        let page = Task { for await _ in Observations({ script.preferences.table.apple }) { start() } }
        defer { page.cancel() }
        #expect(await eventually { !model.entries.isEmpty && model.assets.states.count == model.entries.count })
        #expect(script.preferences.table.apple != nil)
        #expect(await script.models.stateReads.count { $0 == ModelCatalogue.parakeetV3 } == 1)
    }
}
