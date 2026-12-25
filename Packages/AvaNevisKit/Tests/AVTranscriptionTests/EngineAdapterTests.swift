import AVCore
import AVFAudio
import CoreMedia
import Foundation
import Speech
import Testing
@testable import AVTranscription

/// Only what needs no model and no Speech framework call. See the notes "NOT
/// PROVEN" in the adapters.
@Suite struct ParakeetEngineTests {
    private actor FakeSetup: ModelSetupService {
        var current = ModelSetupState.notInstalled
        var folder: URL?
        var isDamaged = false
        let states = Broadcaster<ModelSetupState>()

        func damage() { isDamaged = true }

        func finish(_ folder: URL) {
            self.folder = folder
            current = .ready
            states.send(.ready)
        }

        func models() -> [ModelDescriptor] { [] }
        func state(of model: ModelID) -> ModelSetupState { current }
        func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> { states.stream(initial: current) }
        func install(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never install") }
        func cancel(_ model: ModelID) {}
        func remove(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never remove") }
        func installedLocation(of model: ModelID) -> URL? { folder }
        func verifiedLocation(of model: ModelID) -> URL? { isDamaged ? nil : folder }
    }

    @Test func theNetworkIsOffOnceAnEngineExists() {
        _ = ParakeetEngine(setup: FakeSetup(), encoder: .standard)
        #expect(ParakeetEngine.networkIsOff)
    }

    @Test func theRealQueueTurnsTheNetworkOffWhenItTouchesTheEngine() async throws {
        let world = try World()
        let queue = TranscriptionQueue(
            library: world.library, decoder: world.decoder, modelSetup: FakeSetup(), speechAssets: AppleSpeechAssets(),
            gate: HeavyWorkGate(), directories: world.directories
        )
        #expect(await queue.availability(of: .parakeetV3, language: "de") == .needsSetup)
        #expect(ParakeetEngine.networkIsOff)
    }

    @Test func availabilityFollowsSetupAndLanguage() async {
        let setup = FakeSetup()
        let engine = ParakeetEngine(setup: setup, encoder: .standard)
        #expect(await engine.availability(language: nil) == .needsSetup)
        #expect(await engine.availability(language: "fa") == .unsupportedLanguage)
        var signals = await engine.readySignals(language: nil).makeAsyncIterator()
        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        #expect(await signals.next() != nil)
        for language in [nil, "auto", "de", "de-CH"] { #expect(await engine.availability(language: language) == .ready) }
    }

    @Test func aModelThatFailsItsCheckIsNotLoaded() async {
        let setup = FakeSetup()
        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        await setup.damage()
        let engine = ParakeetEngine(setup: setup, encoder: .standard)
        await #expect(throws: EngineFailure.modelNotInstalled) { _ = try await engine.prepare(language: nil) }
    }

    @Test func aBrokenModelFolderIsReportedAndLeftAsItIs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("\(name).mlmodelc"), withIntermediateDirectories: true)
        }
        let setup = FakeSetup()
        await setup.finish(folder)
        let engine = ParakeetEngine(setup: setup, encoder: .standard)
        await #expect(throws: EngineFailure.loadFailed("Missing model file: parakeet_vocab.json")) { _ = try await engine.prepare(language: nil) }

        // Goes into FluidAudio's own loader, which refuses the vocabulary.
        try Data("{}".utf8).write(to: folder.appendingPathComponent("parakeet_vocab.json"))
        await #expect(throws: EngineFailure.self) { _ = try await engine.prepare(language: nil) }
        // And with a whole vocabulary, Core ML refuses the empty model folder.
        let vocabulary = Dictionary(uniqueKeysWithValues: (0..<8192).map { (String($0), "t") })
        try JSONEncoder().encode(vocabulary).write(to: folder.appendingPathComponent("parakeet_vocab.json"))
        await #expect(throws: EngineFailure.self) { _ = try await engine.prepare(language: nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 5)
    }
}

@Suite struct AppleSpeechTests {
    private actor FakeSystem: SpeechAssetSystem {
        nonisolated let isAvailable: Bool
        var current = SpeechAssetStatus.notInstalled
        var fails = false
        var hangs = false
        private(set) var installs = 0
        private(set) var releases = 0

        init(available: Bool = true) { isAvailable = available }

        func set(fails: Bool = false, hangs: Bool = false) { (self.fails, self.hangs) = (fails, hangs) }
        func supportedLocales() -> [Locale] { [Locale(identifier: "en_US"), Locale(identifier: "de_DE")] }
        func supportedLocale(for language: String?) -> Locale? {
            supportedLocales().first { $0.language.languageCode == Locale(identifier: language ?? "en").language.languageCode }
        }
        func status(of locale: Locale) -> SpeechAssetStatus { current }
        func install(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
            installs += 1
            progress(0.5)
            if hangs { try await Task.sleep(for: .seconds(3600)) }
            if fails { throw URLError(.notConnectedToInternet) }
            current = .installed
        }
        func release(_ locale: Locale) { releases += 1; current = .notInstalled }
    }

    private func engine(_ assets: AppleSpeechAssets) -> AppleSpeechEngine {
        AppleSpeechEngine(assets: assets, environment: World.environment)
    }

    @Test func askingNeverInstalls() async {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        let engine = engine(assets)
        #expect(await engine.availability(language: "de") == .needsSetup)
        #expect(await engine.availability(language: "fa") == .unsupportedLanguage)
        #expect(await engine.descriptor().languages == ["de-DE", "en-US"])
        #expect(await assets.state(for: "de") == .notInstalled)
        await #expect(throws: EngineFailure.modelNotInstalled) { _ = try await engine.prepare(language: "de") }
        #expect(await system.installs == 0)
    }

    @Test func anUnsupportedDeviceSaysSo() async {
        let engine = engine(AppleSpeechAssets(system: FakeSystem(available: false)))
        guard case .unsupportedDevice = await engine.availability(language: "en") else {
            Issue.record("should be unsupported")
            return
        }
    }

    @Test func installReportsProgressAndSignalsTheQueue() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        let engine = engine(assets)
        var signals = await engine.readySignals(language: "de").makeAsyncIterator()
        var states = await assets.stateStream(for: "de").makeAsyncIterator()
        #expect(await states.next() == .notInstalled)
        try await assets.install(language: "de")
        #expect(await states.next() == .downloading(receivedBytes: 0, totalBytes: nil, fraction: 0))
        #expect(await signals.next() != nil)
        #expect(await engine.availability(language: "de") == .ready)
        #expect(await engine.identity(language: "de") == EngineModelIdentity(model: "de-DE", revision: nil, variant: "26.1"))
        await assets.release(language: "de")
        #expect(await assets.state(for: "de") == .notInstalled)
    }

    @Test func aFailedOrCancelledInstallIsNotReady() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.set(fails: true)
        await #expect(throws: ModelSetupError.self) { try await assets.install(language: "de") }
        guard case .failed = await assets.state(for: "de") else {
            Issue.record("should be failed")
            return
        }
        await system.set(hangs: true)
        let install = Task { try await assets.install(language: "de") }
        try await eventually("the install runs") { await system.installs == 2 }
        await #expect(throws: ModelSetupError.busy) { try await assets.install(language: "de") }
        await assets.cancel(language: "de")
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await assets.state(for: "de") == .notInstalled)
    }

    @Test func aRefusedAssetNeedsSetupAgain() async throws {
        let assets = AppleSpeechAssets(system: FakeSystem())
        try await assets.install(language: "en")
        await assets.assetWasRefused(Locale(identifier: "en_US"))
        #expect(await engine(assets).availability(language: "en") == .needsSetup)
        try await assets.install(language: "en")
        #expect(await engine(assets).availability(language: "en") == .ready)
    }

    // MARK: The app's claim on a language

    private actor FakeInventory: SpeechAssetInventory {
        enum Install: Sendable { case works, fails, hangs }

        private(set) var reserved: [Locale]
        private(set) var calls: [String] = []
        private let install: Install

        init(reserved: [Locale] = [], install: Install) { (self.reserved, self.install) = (reserved, install) }

        func reservedLocales() -> [Locale] { reserved }
        func reserve(_ locale: Locale) {
            calls.append("reserve")
            if !reserved.contains(locale) { reserved.append(locale) }
        }
        func downloadAndInstall(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
            calls.append("install")
            switch install {
            case .works: break
            case .fails: throw URLError(.notConnectedToInternet)
            case .hangs: try await Task.sleep(for: .seconds(3600))
            }
        }
        func release(_ locale: Locale) async {
            // A call that gives up when its task was cancelled must not lose the release.
            if Task.isCancelled { return }
            calls.append("release")
            reserved.removeAll { $0 == locale }
        }
    }

    private static let german = Locale(identifier: "de_DE")

    @Test func aFailedInstallGivesTheClaimBack() async {
        let inventory = FakeInventory(install: .fails)
        await #expect(throws: URLError.self) { try await SystemSpeechAssets(inventory: inventory).install(Self.german) { _ in } }
        #expect(await inventory.calls == ["reserve", "install", "release"])
        #expect(await inventory.reserved.isEmpty)
    }

    @Test func aCancelledInstallGivesTheClaimBack() async throws {
        let inventory = FakeInventory(install: .hangs)
        let install = Task { try await SystemSpeechAssets(inventory: inventory).install(Self.german) { _ in } }
        try await eventually("the install runs") { await inventory.calls.last == "install" }
        install.cancel()
        await #expect(throws: CancellationError.self) { try await install.value }
        #expect(await inventory.reserved.isEmpty)
    }

    @Test func aFinishedInstallKeepsTheClaim() async throws {
        let inventory = FakeInventory(install: .works)
        try await SystemSpeechAssets(inventory: inventory).install(Self.german) { _ in }
        #expect(await inventory.calls == ["reserve", "install"])
        #expect(await inventory.reserved == [Self.german])
    }

    @Test func anEarlierClaimSurvivesAFailedInstall() async {
        let inventory = FakeInventory(reserved: [Self.german], install: .fails)
        await #expect(throws: URLError.self) { try await SystemSpeechAssets(inventory: inventory).install(Self.german) { _ in } }
        #expect(await inventory.reserved == [Self.german])
    }

    @Test func descriptorInventsNoSize() async throws {
        let descriptor = try #require(await AppleSpeechAssets(system: FakeSystem()).descriptor(for: "de"))
        #expect(descriptor.kind == .systemAsset && descriptor.downloadSize == nil && descriptor.revision == nil)
        #expect(descriptor.purpose.contains("up to date by itself"))
    }

    // MARK: Mapping

    private func range(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000), end: CMTime(seconds: end, preferredTimescale: 1000))
    }

    private func run(_ text: String, _ start: Double, _ end: Double) -> AttributedString {
        var result = AttributedString(text)
        result.audioTimeRange = range(start, end)
        return result
    }

    @Test func timedRunsBecomeWords() {
        let text = run("Good", 0, 0.4) + run(" morning", 0.4, 1) + AttributedString(".") + run(" See you", 1.2, 2)
        let words = PieceAssembly.words(from: AppleSpeechEngine.tokens(from: text, range: range(0, 2)))
        #expect(words.map(\.text) == ["Good", "morning.", "See", "you"])
        #expect(words[1].start == 0.4 && words[1].end == 1)
        #expect(words[2].start == 1.2 && abs(words[2].end - 1.6) < 1e-6 && abs(words[3].end - 2) < 1e-6)
    }

    @Test func textWithoutTimesFallsBackToTheResult() {
        let words = PieceAssembly.words(from: AppleSpeechEngine.tokens(from: AttributedString("Hi there"), range: range(3, 5)))
        #expect(words.map(\.text) == ["Hi", "there"])
        #expect(words.allSatisfy { $0.start == 3 })
    }

    @Test func audioIsConvertedForTheModel() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let buffer = try AppleSpeechEngine.buffer([Float](repeating: 0.5, count: 16_000), format: format)
        #expect(buffer.frameLength == 16_000)
        #expect(abs(Int(try #require(buffer.int16ChannelData)[0][8_000]) - 16_384) <= 1)
    }
}
