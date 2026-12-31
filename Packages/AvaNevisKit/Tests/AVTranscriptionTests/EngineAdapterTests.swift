import AVCore
import AVFAudio
import CoreMedia
import Foundation
import Speech
import Synchronization
import Testing
@testable import AVTranscription

/// Only what needs no model and no Speech framework call. See the notes "NOT
/// PROVEN" in the adapters.
@Suite struct ParakeetEngineTests {
    private actor FakeSetup: ModelSetupService {
        var current = ModelSetupState.notInstalled
        var folder: URL?
        var isDamaged = false
        private(set) var verifications = 0
        /// What was asked for the use of the files, in order.
        private(set) var calls: [String] = []
        private(set) var held: Set<ModelReservation> = []
        private var isHeld = false
        let variant: String?
        let states = Broadcaster<ModelSetupState>()

        init(variant: String? = "int8-v2") { self.variant = variant }

        func damage() { isDamaged = true }
        /// `reserve` does not answer until let go, also when cancelled.
        func hold(_ held: Bool) { isHeld = held }
        func note(_ call: String) { calls.append(call) }
        func set(_ state: ModelSetupState) {
            current = state
            states.send(state)
        }

        /// An older set is on the device. Its folder is not offered.
        func requireUpdate() {
            current = .updateRequired
            states.send(.updateRequired)
        }

        func finish(_ folder: URL) {
            self.folder = folder
            current = .ready
            states.send(.ready)
        }

        func models() -> [ModelDescriptor] {
            [ModelDescriptor(
                id: ParakeetEngine.model, name: "", purpose: "", kind: .pinnedDownload, downloadSize: 1,
                source: nil, revision: "rev", variant: variant, license: nil, attribution: nil
            )]
        }
        func state(of model: ModelID) -> ModelSetupState { current }
        func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> { states.stream(initial: current) }
        func install(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never install") }
        func cancel(_ model: ModelID) {}
        func remove(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never remove") }
        func installedLocation(of model: ModelID) -> URL? { folder }
        func reserve(_ model: ModelID) async -> ModelReservation? {
            calls.append("reserve")
            while isHeld { await Task.yield() }
            verifications += 1
            guard !isDamaged, let folder else { return nil }
            let reservation = ModelReservation(model: model, folder: folder)
            held.insert(reservation)
            return reservation
        }
        func finishedLoading(_ reservation: ModelReservation) { calls.append("loaded") }
        func release(_ reservation: ModelReservation) {
            calls.append("release")
            #expect(held.remove(reservation) != nil)
        }
    }

    /// Hears nothing. A load and a window can hang, also when cancelled.
    private actor FakeModel: LoadedParakeet {
        enum Call { case load, window }
        let setup: FakeSetup
        private(set) var loads = 0
        private(set) var windows = 0
        private var hanging: Call?
        private var hung: [UnsafeContinuation<Void, Never>] = []

        init(_ setup: FakeSetup, hangs: Call? = nil) { (self.setup, hanging) = (setup, hangs) }

        private func wait(_ call: Call) async { if hanging == call { await withUnsafeContinuation { hung.append($0) } } }
        func endHang() {
            hanging = nil
            for call in hung { call.resume() }
            hung = []
        }
        func load() async -> FakeModel {
            loads += 1
            await wait(.load)
            return self
        }
        func transcribe(_ samples: [Float]) async throws -> [TimedToken] {
            windows += 1
            await wait(.window)
            return []
        }
        func release() async { await setup.note("freed") }
    }

    /// A folder with empty model folders and a vocabulary that is not one.
    private func modelFolder(encoderFile: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for name in ["Preprocessor.mlmodelc", encoderFile, "Decoder.mlmodelc", "JointDecisionv3.mlmodelc"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("parakeet_vocab.json"))
        return folder
    }

    // MARK: Which encoder

    @Test(arguments: [
        (ParakeetEncoder.palettized, "int8", "Encoder.mlmodelc"),
        (.corrected, "int8-v2", "Encoder_v2.mlmodelc"),
        (.int4, "int4", "EncoderInt4.mlmodelc"),
    ])
    func eachEncoderHasItsOwnFilesAndTheLibraryAgrees(encoder: ParakeetEncoder, variant: String, file: String) throws {
        #expect(encoder.rawValue == variant)
        #expect(ParakeetEncoder(rawValue: variant) == encoder)
        #expect(encoder.requiredFiles.count == 5)
        #expect(Set(encoder.requiredFiles) == ["Preprocessor.mlmodelc", file, "Decoder.mlmodelc", "JointDecisionv3.mlmodelc", "parakeet_vocab.json"])
        let library = ParakeetEngine.libraryNames(for: encoder)
        #expect(library.variant == variant && library.encoderFile == file)

        // Complete for this encoder, and for no other.
        let folder = try modelFolder(encoderFile: file)
        defer { try? FileManager.default.removeItem(at: folder) }
        for other in ParakeetEncoder.allCases {
            #expect(ParakeetEngine.missingFile(in: folder, encoder: other) == (other == encoder ? nil : other.fileName))
        }
    }

    @Test(arguments: ["", "int8v2", "INT8-V2", "int8-v3", "Encoder_v2.mlmodelc"])
    func anUnknownVariantHasNoEncoder(variant: String) {
        #expect(ParakeetEncoder(rawValue: variant) == nil)
    }

    @Test func whatIsStoredNamesTheEncoder() async {
        var identities: [ParakeetEncoder: EngineModelIdentity] = [:]
        var keys: Set<String> = []
        for encoder in ParakeetEncoder.allCases {
            let engine = ParakeetEngine(setup: FakeSetup(variant: encoder.rawValue), encoder: encoder)
            identities[encoder] = await engine.identity(language: nil)
            keys.insert(await engine.loadKey(language: nil))
        }
        let name = "parakeet-tdt-0.6b-v3-coreml"
        #expect(identities == [
            .palettized: EngineModelIdentity(model: name, revision: "rev", variant: "Encoder.mlmodelc"),
            .corrected: EngineModelIdentity(model: "\(name) (int8-v2)", revision: "rev", variant: "Encoder_v2.mlmodelc"),
            .int4: EngineModelIdentity(model: "\(name) (int4)", revision: "rev", variant: "EncoderInt4.mlmodelc"),
        ])
        #expect(keys.count == 3)
    }

    @Test func anOlderInstalledSetNeedsSetup() async {
        let setup = FakeSetup()
        await setup.requireUpdate()
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
        #expect(await engine.availability(language: nil) == .needsSetup)
        await #expect(throws: EngineFailure.modelNotInstalled) { _ = try await engine.prepare(language: nil) }
    }

    @Test(arguments: ["int8", "int4", nil] as [String?])
    func anotherPinnedVariantIsNeitherReadyNorLoaded(variant: String?) async throws {
        // Even when the right files are there.
        let folder = try modelFolder(encoderFile: "Encoder_v2.mlmodelc")
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = FakeSetup(variant: variant)
        await setup.finish(folder)
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
        #expect(await engine.availability(language: nil) == .needsSetup)
        await #expect(throws: EngineFailure.loadFailed("The pinned model variant is \(variant ?? "unknown"), this engine needs int8-v2")) {
            _ = try await engine.prepare(language: nil)
        }
        #expect(await setup.verifications == 0)
    }

    /// The exact message is the adapter's own: the library was not reached.
    @Test(arguments: [(ParakeetEncoder.corrected, ParakeetEncoder.palettized), (.palettized, .corrected)])
    func aFolderWithTheOtherSetIsNotLoaded(encoder: ParakeetEncoder, onDisk: ParakeetEncoder) async throws {
        let folder = try modelFolder(encoderFile: onDisk.fileName)
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = FakeSetup(variant: encoder.rawValue)
        await setup.finish(folder)
        let engine = ParakeetEngine(setup: setup, encoder: encoder)
        await #expect(throws: EngineFailure.loadFailed("Missing model file: \(encoder.fileName)")) {
            _ = try await engine.prepare(language: nil)
        }
    }

    /// The library opens this one too when it is there. No pinned set lists it, so
    /// the store has not checked it.
    @Test func aModelTheSetDoesNotListIsNotLoaded() async throws {
        let folder = try modelFolder(encoderFile: "Encoder_v2.mlmodelc")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("CtcHead.mlmodelc"), withIntermediateDirectories: true)
        let setup = FakeSetup()
        await setup.finish(folder)
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
        await #expect(throws: EngineFailure.loadFailed("Unexpected model file: CtcHead.mlmodelc")) {
            _ = try await engine.prepare(language: nil)
        }
    }

    /// A recording can begin, or the app be left, while the files are checked.
    @Test func nothingIsLoadedWhenTheAnswerChangedDuringTheCheck() async throws {
        let folder = try modelFolder(encoderFile: "Encoder_v2.mlmodelc")
        defer { try? FileManager.default.removeItem(at: folder) }
        struct Opened: Error {}
        let setup = FakeSetup()
        await setup.finish(folder)
        await setup.hold(true)
        let engine = ParakeetEngine(setup: setup, encoder: .corrected) { _ in
            Issue.record("it was loaded")
            throw Opened()
        }
        let mayLoad = Mutex(true)
        let loading = Task { try await engine.prepare(language: nil) { mayLoad.withLock { $0 } } }
        while await !setup.calls.contains("reserve") { await Task.yield() }
        mayLoad.withLock { $0 = false }
        await setup.hold(false)
        await #expect(throws: NotNow.self) { _ = try await loading.value }
        #expect(await setup.held.isEmpty)
    }

    // MARK: With the queue

    @Test func aWaitingJobStartsWhenTheUpdateIsInstalled() async throws {
        let world = try World(seconds: 10)
        try await world.add()
        let setup = FakeSetup()
        await setup.requireUpdate()
        let queue = await world.launch(parakeet: ParakeetEngine(setup: setup, encoder: .corrected))
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .waiting(.needsModelSetup))
        #expect(world.log.count("prepare") == 0)

        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        try await queue.wait(for: .completed)
        let run = try #require(await world.library.transcripts[World.id]?.engineRun)
        #expect(run.model == "parakeet-tdt-0.6b-v3-coreml (int8-v2)" && run.modelRevision == "rev")
    }

    /// The corrected and the original set have the same revision, so only the encoder
    /// tells their checkpoints apart.
    @Test(arguments: [ParakeetEncoder.palettized, .corrected])
    func aCheckpointIsContinuedOnlyWithTheSameEncoder(next: ParakeetEncoder) async throws {
        func engine(_ encoder: ParakeetEncoder) async -> ParakeetEngine {
            let setup = FakeSetup(variant: encoder.rawValue)
            await setup.finish(URL(fileURLWithPath: "/nowhere"))
            return ParakeetEngine(setup: setup, encoder: encoder)
        }
        let world = try World()
        try await world.add()
        let first = await world.launch(parakeet: await engine(.palettized)) { $0.behaviours = [2: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: World.request)
        let before = world.engine
        try await eventually("two windows are done") { await before.offsets.count == 3 }

        world.words = world.words.map { SpokenWord(start: $0.start, end: $0.end, text: "new" + $0.text) }
        let second = await world.launch(parakeet: await engine(next))
        await second.resumePending()
        try await second.wait(for: .completed)

        let restarted = next == .corrected
        #expect(await world.engine.offsets.count == (restarted ? 3 : 1))
        let transcript = try #require(await world.library.transcripts[World.id])
        #expect(transcript.wordTexts.count == 80)
        #expect(transcript.wordTexts.allSatisfy { $0.hasPrefix("new") } == restarted)
        #expect(transcript.engineRun.model == next.modelName)
    }

    @Test func theQueueGivesItTheSoundEvenedOut() async throws {
        let world = try World()
        try await world.add()
        let setup = FakeSetup(variant: ParakeetEncoder.corrected.rawValue)
        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        let queue = await world.launch(parakeet: ParakeetEngine(setup: setup, encoder: .corrected)) { $0.keepsSounds = true }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        // A steady tone of 0.24 with pauses, raised to the level aimed at.
        for sound in await world.engine.sounds.values { #expect(abs(sound.map(abs).max()! - EvenedSound.target) < 0.01) }
        #expect(await world.engine.sounds.count == 3)
    }

    // MARK: Setup and loading

    @Test func theNetworkIsOffOnceAnEngineExists() {
        _ = ParakeetEngine(setup: FakeSetup(), encoder: .corrected)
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
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
        #expect(await engine.availability(language: nil) == .needsSetup)
        #expect(await engine.availability(language: "fa") == .unsupportedLanguage)
        var signals = await engine.readySignals(language: nil).makeAsyncIterator()
        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        #expect(await signals.next() != nil)
        for language in [nil, "auto", "de", "de-CH"] { #expect(await engine.availability(language: language) == .ready) }
    }

    /// A model that is being loaded is installed. An older or missing set is not.
    @Test func aModelBeingLoadedIsStillAvailable() async {
        let setup = FakeSetup()
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        await setup.set(.preparing)
        #expect(await engine.availability(language: nil) == .ready)
        for state in [ModelSetupState.updateRequired, .notInstalled, .verifying, .removing] {
            await setup.set(state)
            #expect(await engine.availability(language: nil) == .needsSetup)
        }
    }

    @Test func aLoadThatFailsHoldsNothing() async throws {
        let folder = try modelFolder(encoderFile: "Encoder_v2.mlmodelc")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Core ML refuses the empty model folders.
        let broken = FakeSetup()
        await broken.finish(folder)
        let engine = ParakeetEngine(setup: broken, encoder: .corrected)
        await #expect(throws: EngineFailure.self) { _ = try await engine.prepare(language: nil) }
        #expect(await broken.calls == ["reserve", "release"])
        await engine.unload()
        #expect(await broken.calls == ["reserve", "release"])

        let damaged = FakeSetup()
        await damaged.damage()
        await #expect(throws: EngineFailure.modelNotInstalled) { _ = try await ParakeetEngine(setup: damaged, encoder: .corrected).prepare(language: nil) }
        #expect(await damaged.calls == ["reserve"])
    }

    // MARK: How long the files are held

    /// An installed set of empty files, a model that hears nothing, and the real engine.
    private func loadable(hangs: FakeModel.Call? = nil) async throws -> (folder: URL, setup: FakeSetup, model: FakeModel, engine: ParakeetEngine) {
        let folder = try modelFolder(encoderFile: "Encoder_v2.mlmodelc")
        let setup = FakeSetup()
        await setup.finish(folder)
        let model = FakeModel(setup, hangs: hangs)
        return (folder, setup, model, ParakeetEngine(setup: setup, encoder: .corrected) { _ in await model.load() })
    }

    @Test func theFilesAreHeldFromTheLoadUntilTheModelHasLeft() async throws {
        let (folder, setup, _, engine) = try await loadable()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await engine.prepare(language: nil)
        #expect(await setup.held.count == 1)
        // Again, as after a failed window: never two at once.
        _ = try await engine.prepare(language: nil)
        #expect(await setup.held.count == 1)
        await engine.unload()
        await engine.unload()
        #expect(await setup.held.isEmpty)
        #expect(await setup.calls == ["reserve", "loaded", "freed", "release", "reserve", "loaded", "freed", "release"])
    }

    /// The queue gives up on a load that takes too long. The call itself goes on.
    @Test func anAbandonedLoadHoldsTheFilesUntilItsModelIsFreed() async throws {
        let (folder, setup, model, engine) = try await loadable(hangs: .load)
        defer { try? FileManager.default.removeItem(at: folder) }
        let load = Task { _ = try await engine.prepare(language: nil) }
        try await eventually("it loads") { await model.loads == 1 }
        load.cancel()
        for _ in 0..<100 { await Task.yield() }
        #expect(await setup.held.count == 1)
        await model.endHang()
        _ = await load.result
        #expect(await setup.held.count == 1)
        await engine.unload()
        #expect(await setup.held.isEmpty)
    }

    /// Loading takes up to a minute and cannot be stopped.
    @Test func aJobCancelledWhileTheFilesAreCheckedLoadsNothing() async throws {
        let (folder, setup, model, engine) = try await loadable()
        defer { try? FileManager.default.removeItem(at: folder) }
        await setup.hold(true)
        let load = Task { _ = try await engine.prepare(language: nil) }
        try await eventually("it waits") { await setup.calls == ["reserve"] }
        load.cancel()
        await setup.hold(false)
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(await model.loads == 0)
        #expect(await setup.calls == ["reserve", "release"])
    }

    @Test func aCancelledJobHoldsTheFilesUntilItsHungWindowEnds() async throws {
        let (folder, setup, model, engine) = try await loadable(hangs: .window)
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = try World(seconds: 10)
        try await world.add()
        let queue = await world.launch(parakeet: engine, scriptsModel: false)
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("a window runs") { await model.windows == 1 }
        await queue.cancel(World.id)
        // The queue waits a minute, and then gives the call up.
        world.time.isRunning = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(await setup.held.count == 1)
        await model.endHang()
        try await eventually("the files are let go") { await setup.held.isEmpty }
        #expect(await setup.calls == ["reserve", "loaded", "freed", "release"])
    }

    @Test func aQueueWithNothingToDoLetsGoAtOnceAndAPausedOneAfterItsDelay() async throws {
        let (folder, setup, model, engine) = try await loadable(hangs: .window)
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = try World()
        try await world.add()
        let queue = await world.launch(parakeet: engine, scriptsModel: false)
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("a window runs") { await model.windows == 1 }
        await world.desk.setAppActive(false)
        await model.endHang()
        try await queue.wait(for: .waiting(.appNotActive))
        #expect(await setup.held.count == 1)
        world.time.letsThrough = .seconds(30)
        try await eventually("a paused queue lets go") { await setup.held.isEmpty }

        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        try await eventually("an idle queue lets go") { await setup.held.isEmpty }
        #expect(await model.loads == 2)
    }

    @Test func aModelThatFailsItsCheckIsNotLoaded() async {
        let setup = FakeSetup()
        await setup.finish(URL(fileURLWithPath: "/nowhere"))
        await setup.damage()
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
        await #expect(throws: EngineFailure.modelNotInstalled) { _ = try await engine.prepare(language: nil) }
    }

    @Test func aBrokenModelFolderIsReportedAndLeftAsItIs() async throws {
        let folder = try modelFolder(encoderFile: "Encoder_v2.mlmodelc")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.removeItem(at: folder.appendingPathComponent("parakeet_vocab.json"))
        let setup = FakeSetup()
        await setup.finish(folder)
        let engine = ParakeetEngine(setup: setup, encoder: .corrected)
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
        /// The progress callbacks of every install, to report from a test.
        private(set) var reports: [@Sendable (Double) -> Void] = []

        enum Question { case status, locale }
        private var holds: Question?
        private var held: CheckedContinuation<Void, Never>?
        var isHolding: Bool { held != nil }

        init(available: Bool = true) { isAvailable = available }

        /// The next question of this kind gets the answer of its time, but only after `release()`.
        func hold(_ question: Question) { holds = question }
        func release() { held?.resume(); held = nil }
        private func wait(_ question: Question) async {
            guard holds == question else { return }
            holds = nil
            await withCheckedContinuation { held = $0 }
        }

        func set(fails: Bool = false, hangs: Bool = false) { (self.fails, self.hangs) = (fails, hangs) }
        func supportedLocales() -> [Locale] { [Locale(identifier: "en_US"), Locale(identifier: "de_DE")] }
        func reservedLocales() -> [Locale] { [Locale(identifier: "en_US")] }
        func supportedLocale(for language: String?) async -> Locale? {
            await wait(.locale)
            return supportedLocales().first { $0.language.languageCode == Locale(identifier: language ?? "en").language.languageCode }
        }
        func status(of locale: Locale) async -> SpeechAssetStatus {
            let answer = current
            await wait(.status)
            return answer
        }
        func install(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
            installs += 1
            reports.append(progress)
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

    @Test func cancellingTheCallerCancelsTheInstall() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.set(hangs: true)
        let install = Task { try await assets.install(language: "de") }
        try await eventually("the install runs") { await system.installs == 1 }
        install.cancel()
        try await eventually("the install ends") {
            if case .downloading = await assets.state(for: "de") { false } else { true }
        }
        // Only now: without the cancellation this would never come back.
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await assets.state(for: "de") == .notInstalled)
    }

    @Test func aCallerThatHasGivenUpStartsNoDownload() async {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        let install = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await assets.install(language: "de")
        }
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await system.installs == 0)
        #expect(await assets.state(for: "de") == .notInstalled)
    }

    /// The next install cannot begin before the last word about the old one is out.
    @Test func theLastStateOfAnInstallNeverComesAfterTheNextOne() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.set(hangs: true)
        let first = Task { try await assets.install(language: "de") }
        try await eventually("the install runs") { await system.installs == 1 }
        await system.hold(.status)
        await assets.cancel(language: "de")
        try await eventually("the system is asked") { await system.isHolding }
        await system.set()
        await #expect(throws: ModelSetupError.busy) { try await assets.install(language: "de") }
        await system.release()
        await #expect(throws: ModelSetupError.cancelled) { try await first.value }
        #expect(await assets.state(for: "de") == .notInstalled)
        try await assets.install(language: "de")
        #expect(await assets.state(for: "de") == .ready)
    }

    @Test func anInstallThatBeginsWhileTheStateIsAskedForShows() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.set(hangs: true)
        await system.hold(.status)
        let state = Task { await assets.state(for: "de") }
        try await eventually("the system is asked") { await system.isHolding }
        let install = Task { try await assets.install(language: "de") }
        try await eventually("the install runs") { await system.installs == 1 }
        await system.release()
        guard case .downloading = await state.value else {
            Issue.record("an old answer")
            return
        }
        await assets.cancel(language: "de")
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
    }

    @Test(arguments: [("de", "de"), ("de_DE", "de-DE"), ("de-DE", "de_DE"), ("de", "de-DE"), ("de-DE", "de")])
    func aCancelBeforeTheInstallHasFoundItsLanguageCounts(installed: String, cancelled: String) async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.hold(.locale)
        let install = Task { try await assets.install(language: installed) }
        try await eventually("the language is looked up") { await system.isHolding }
        await assets.cancel(language: cancelled)
        await system.release()
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await system.installs == 0)
        // Only that one.
        try await assets.install(language: installed)
        #expect(await assets.state(for: "de") == .ready)
    }

    /// The cancel is still looking for the language when the user agrees again.
    @Test func aCancelEndsNoInstallThatBeganAfterIt() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.set(hangs: true)
        await system.hold(.locale)
        let cancel = Task { await assets.cancel(language: "de-DE") }
        try await eventually("the language is looked up") { await system.isHolding }
        let install = Task { try await assets.install(language: "de") }
        try await eventually("the install runs") { await system.installs == 1 }
        await system.release()
        await cancel.value
        // An install that was cancelled is over by then.
        try await Task.sleep(for: .milliseconds(50))
        guard case .downloading = await assets.state(for: "de") else { Issue.record("it was cancelled"); return }
        await assets.cancel(language: "de")
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
    }

    @Test func progressNeverGoesBackAndALateReportChangesNothing() async throws {
        let system = FakeSystem()
        let assets = AppleSpeechAssets(system: system)
        await system.set(hangs: true)
        func shown() async -> Double? {
            if case .downloading(_, _, let fraction) = await assets.state(for: "de") { fraction } else { nil }
        }
        let first = Task { try await assets.install(language: "de") }
        try await eventually("the first report") { await shown() == 0.5 }
        let report = try #require(await system.reports.first)
        report(0.75)
        try await eventually("the next report") { await shown() == 0.75 }
        for worse in [0.6, -1, .nan, .infinity, 0.751] { report(worse) }
        await assets.cancel(language: "de")
        await #expect(throws: ModelSetupError.cancelled) { try await first.value }

        report(0.8)
        #expect(await shown() == nil)
        let second = Task { try await assets.install(language: "de") }
        try await eventually("the second install reports") { await shown() == 0.5 }
        // From the first install, and news to it: ignored by the newer one, or its own next
        // report would be a step back.
        report(0.95)
        try await Task.sleep(for: .milliseconds(20))
        let own = try #require(await system.reports.last)
        own(0.6)
        try await eventually("the second install's own report") { await shown() == 0.6 }
        own(1)
        try await eventually("the end") { await shown() == 1 }
        await assets.cancel(language: "de")
        await #expect(throws: ModelSetupError.cancelled) { try await second.value }
    }

    @Test func onlyVisibleStepsArePassedOn() {
        let steps = ProgressSteps()
        #expect([0, 0.004, 0.02, 0.025, 0.01, .nan, -.infinity, 0.995, 1, 1, 2].map(steps.next)
            == [nil, nil, 0.02, nil, nil, nil, nil, 0.995, 1, nil, nil])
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

    /// So that a pack from before the languages could be chosen can still be removed.
    @Test func theClaimedLanguagesCanBeAskedFor() async {
        #expect(await AppleSpeechAssets(system: FakeSystem()).reservedLanguages() == ["en-US"])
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

    @Test(arguments: [0, 1, 48_000]) func samplesAreCopiedAsTheyAre(count: Int) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let samples = (0..<count).map { Float(sin(Double($0) * 0.05)) }
        let buffer = try AppleSpeechEngine.buffer(samples, format: format)
        #expect(Array(UnsafeBufferPointer(start: try #require(buffer.floatChannelData)[0], count: Int(buffer.frameLength))) == samples)
    }

    /// Window after window gets exactly what a converter of its own would give it, also
    /// after a longer one, a shorter one and a loud one.
    @Test(arguments: [
        (AVAudioCommonFormat.pcmFormatInt16, 16_000.0), (.pcmFormatFloat32, 16_000), (.pcmFormatInt16, 24_000),
        (.pcmFormatFloat32, 48_000), (.pcmFormatFloat32, 44_100), (.pcmFormatInt16, 8_000),
    ])
    func everyWindowIsConvertedAsIfItWereTheFirst(common: AVAudioCommonFormat, rate: Double) throws {
        let format = try #require(AVAudioFormat(commonFormat: common, sampleRate: rate, channels: 1, interleaved: true))
        let source = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        func fresh(_ samples: [Float]) throws -> [UInt8] {
            let input = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(max(1, samples.count))))
            for (index, sample) in samples.enumerated() { input.floatChannelData![0][index] = sample }
            input.frameLength = AVAudioFrameCount(samples.count)
            if format == source { return bytes(input) }
            let converter = try #require(AVAudioConverter(from: source, to: format))
            let capacity = AVAudioFrameCount(Double(samples.count) * rate / 16_000 + 4_096)
            let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
            nonisolated(unsafe) var pending: AVAudioPCMBuffer? = input
            let status = converter.convert(to: output, error: nil) { _, state in
                defer { pending = nil }
                state.pointee = pending == nil ? .endOfStream : .haveData
                return pending
            }
            #expect(status != .error)
            return bytes(output)
        }
        func bytes(_ buffer: AVAudioPCMBuffer) -> [UInt8] {
            let list = buffer.audioBufferList.pointee.mBuffers
            return Array(UnsafeRawBufferPointer(start: list.mData, count: Int(list.mDataByteSize)))
        }

        for (index, count) in [51_200, 16_001, 1, 512_000, 480, 0, 300_007, 300_007].enumerated() {
            let samples = (0..<count).map { Float(sin(Double($0 * (index + 1)) * 0.05)) * (index % 3 == 0 ? 1.2 : 0.3) }
            let expected = try fresh(samples)
            #expect(count == 0 || !expected.isEmpty)
            #expect(try bytes(AppleSpeechEngine.buffer(samples, format: format)) == expected, "window \(index)")
        }
    }
}
