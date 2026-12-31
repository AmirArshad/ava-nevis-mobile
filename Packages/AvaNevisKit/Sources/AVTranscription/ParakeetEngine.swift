import AVCore
@preconcurrency import CoreML
import FluidAudio
import Foundation

// Parakeet v3 through FluidAudio. This is the only file of this module that may
// import FluidAudio, and `FluidAudioRuntime` the only type that may call it. The
// other door is `SpeakerRuntime` in AVSpeakers, under the same rules.
//
// NOT PROVEN: nothing here has run against real model files, neither the corrected
// encoder nor the older ones. Tests cover the choice of files, the checks before a
// load, what is stored about a run, the token mapping and the offline switch.

/// Which encoder the engine is built for. The raw value is the variant id in the
/// model catalogue, so `ParakeetEncoder(rawValue:)` finds the encoder of a pinned
/// variant, and `nil` means that this version of the app cannot run it. The engine
/// never looks for another encoder than its own.
public enum ParakeetEncoder: String, CaseIterable, Sendable {
    /// `Encoder.mlmodelc`, the original file. FluidAudio calls it "int8"; its source
    /// says the weights are 6-bit palettized and that it can corrupt words, depending
    /// on the audio that follows (its issue #760).
    case palettized = "int8"
    /// `Encoder_v2.mlmodelc`, rebuilt with 8-bit weights. FluidAudio's source says it
    /// avoids that fault. What the app uses.
    case corrected = "int8-v2"
    /// `EncoderInt4.mlmodelc`, the smaller download.
    case int4

    var fileName: String {
        switch self {
        case .palettized: "Encoder.mlmodelc"
        case .corrected: "Encoder_v2.mlmodelc"
        case .int4: "EncoderInt4.mlmodelc"
        }
    }

    /// The model name stored with a transcript. It is the only field there that can
    /// name the encoder: all variants share one revision. The original encoder has no
    /// suffix, so transcripts that were stored without one keep their meaning.
    var modelName: String {
        switch self {
        case .palettized: ParakeetEngine.model.rawValue
        case .corrected, .int4: "\(ParakeetEngine.model.rawValue) (\(rawValue))"
        }
    }

    /// The names `AsrModels.loadLocal` opens for version v3 (`getModelFileNames`
    /// in AsrModels.swift, `ModelNames.ASR` in ModelNames.swift, 0.18.8). It also
    /// opens `CtcHead.mlmodelc` if that is there; see `unexpectedModel`.
    var requiredFiles: [String] {
        ["Preprocessor.mlmodelc", fileName, "Decoder.mlmodelc", "JointDecisionv3.mlmodelc", "parakeet_vocab.json"]
    }
}

/// The only door to FluidAudio in this module.
///
/// FluidAudio can download models, and its normal loader deletes a model folder
/// that fails to load and downloads it again. Two things keep that away from the
/// user's verified files:
///
/// 1. `ModelHub.offlineMode` is on before any other FluidAudio call. The only
///    initialiser of this type sets it, and nothing else in the app but
///    `SpeakerRuntime`, which does the same, calls FluidAudio.
/// 2. Models are loaded with `AsrModels.loadLocal(from:version:)` alone. Read in
///    0.18.8 (ASR/Parakeet/SlidingWindow/TDT/AsrModels.swift): `loadLocal` calls
///    `checkPlatformSupport`, `getModelFileNames`, `parseVocabulary` and
///    `MLModel(contentsOf:configuration:)`, and throws when a file is missing or
///    does not load. It does not go through `ModelHub.loadModels`
///    (Shared/Download/ModelHub.swift), which holds the purge
///    (`ModelCache.purgeCorruptedFiles`) and the download; with offline mode on
///    that function would also rethrow before the purge. `AsrManager.init`,
///    `loadModels(_:)`, `transcribe` and `cleanup` (AsrManager*.swift,
///    ChunkProcessor.swift) do not mention `ModelHub`, `URLSession` or
///    `removeItem`.
///
/// Never add a call to `AsrModels.load`, `loadFromCache`, `loadWithAutoRecovery`,
/// `download` or `downloadAndLoad` here.
private struct FluidAudioRuntime: Sendable {
    /// Neural engine and processor, never the graphics chip: iOS does not allow
    /// graphics work in the background, and the neural engine uses less power.
    ///
    /// This is what the app asks for, and what is stored with a transcript. For the
    /// small preprocessor FluidAudio replaces it with the processor alone
    /// (`.cpuOnly` in AsrModels.swift); that choice is not the app's.
    static let computeUnits = MLComputeUnits.cpuAndNeuralEngine
    static let computeUnitsName = "cpuAndNeuralEngine"

    init() {
        if !ModelHub.offlineMode { ModelHub.offlineMode = true }
    }

    static var isOffline: Bool { ModelHub.offlineMode }

    static func precision(for encoder: ParakeetEncoder) -> ParakeetEncoderPrecision {
        switch encoder {
        case .palettized: .int8
        case .corrected: .int8V2
        case .int4: .int4
        }
    }

    func load(from folder: URL, encoder: ParakeetEncoder) async throws -> AsrManager {
        let models = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AsrModels, any Error>) in
            // Blocks for up to a minute or more on the first load, so not on a
            // thread that Swift concurrency shares.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let configuration = MLModelConfiguration()
                    configuration.computeUnits = Self.computeUnits
                    return try AsrModels.loadLocal(
                        from: folder,
                        version: .v3,
                        configuration: configuration,
                        encoderPrecision: Self.precision(for: encoder)
                    )
                })
            }
        }
        // One chunk at a time: the default of four would hold four sets of
        // buffers, which a phone may not have to spare.
        return AsrManager(config: ASRConfig(parallelChunkConcurrency: 1), models: models)
    }

    /// FluidAudio's encoder takes 15 seconds. It splits our 30-second window into
    /// overlapping chunks and merges them itself. Its whole-file mode is not used:
    /// it returns only at the end and could not be checkpointed.
    func transcribe(_ samples: [Float], with manager: AsrManager) async throws -> [TimedToken] {
        var samples = samples
        // It refuses less than 0.3 seconds.
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: AudioWindow.sampleRate)
        if samples.count < minimum { samples += [Float](repeating: 0, count: minimum - samples.count) }
        var state = try TdtDecoderState()
        // No language is passed: the user's choice is a label for Parakeet, and
        // FluidAudio would filter letters by it.
        let result = try await manager.transcribe(samples, decoderState: &state)
        let tokens = (result.tokenTimings ?? []).map { TimedToken(start: $0.startTime, end: $0.endTime, text: $0.token) }
        // Text without timings would otherwise look like silence.
        if tokens.isEmpty, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EngineFailure.windowFailed("The engine returned text without timings.")
        }
        return tokens
    }

    func release(_ manager: AsrManager) async { await manager.cleanup() }

    struct Loaded: LoadedParakeet {
        let runtime: FluidAudioRuntime
        let manager: AsrManager

        func transcribe(_ samples: [Float]) async throws -> [TimedToken] { try await runtime.transcribe(samples, with: manager) }
        func release() async { await runtime.release(manager) }
    }
}

/// A model in memory. Tests put their own in its place.
protocol LoadedParakeet: Sendable {
    func transcribe(_ samples: [Float]) async throws -> [TimedToken]
    /// Returns when the model has left memory.
    func release() async
}

actor ParakeetEngine: TranscriptionEngine {
    static let model = ModelID(rawValue: "parakeet-tdt-0.6b-v3-coreml")
    static let pinnedRevision = "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe"
    static let languages = EngineTable.parakeetLanguages

    nonisolated let id = EngineID.parakeetV3
    nonisolated let label = "Parakeet v3"
    nonisolated let hasWordTimings = true
    /// It leaves out words, or writes wrong ones, where speech is quiet: evened out it makes a
    /// third as many mistakes there, for a few more in ordinary speech (4.4 to 5 in 100 words).
    nonisolated let hearsEvenedSound = true

    private let setup: any ModelSetupService
    private let encoder: ParakeetEncoder
    private let open: @Sendable (URL) async throws -> any LoadedParakeet
    /// The model and the hold on its files, which lasts as long.
    private var loaded: (model: any LoadedParakeet, files: ModelReservation)?

    init(
        setup: any ModelSetupService, encoder: ParakeetEncoder, open: (@Sendable (URL) async throws -> any LoadedParakeet)? = nil
    ) {
        self.setup = setup
        self.encoder = encoder
        // Made here, because it turns FluidAudio's network off.
        let runtime = FluidAudioRuntime()
        self.open = open ?? { FluidAudioRuntime.Loaded(runtime: runtime, manager: try await runtime.load(from: $0, encoder: encoder)) }
    }

    /// For the test that the switch is on once an engine exists.
    static var networkIsOff: Bool { FluidAudioRuntime.isOffline }

    /// FluidAudio's own names for what is loaded for `encoder`, for the test that
    /// they are the same as ours.
    static func libraryNames(for encoder: ParakeetEncoder) -> (variant: String, encoderFile: String) {
        let precision = FluidAudioRuntime.precision(for: encoder)
        return (precision.rawValue, precision.encoderFileName)
    }

    func descriptor() -> EngineDescriptor {
        EngineDescriptor(
            id: id,
            name: label,
            summary: "Runs on this device after a one-time download. Detects 25 European languages by itself.",
            languages: [],
            requiredModel: Self.model
        )
    }

    /// An older installed set (`updateRequired`) and a pinned set with another
    /// encoder both need setup: neither can be used by this engine.
    func availability(language: String?) async -> EngineAvailability {
        guard Self.supports(language) else { return .unsupportedLanguage }
        guard await setup.state(of: Self.model).isUsable,
              await pinned()?.variant == encoder.rawValue,
              await setup.installedLocation(of: Self.model) != nil
        else { return .needsSetup }
        return .ready
    }

    private func pinned() async -> ModelDescriptor? {
        await setup.models().first { $0.id == Self.model }
    }

    /// No choice and "auto" both mean that the model detects the language.
    static func supports(_ language: String?) -> Bool {
        guard let language, language != "auto" else { return true }
        return Locale(identifier: language).language.languageCode.map { languages.contains($0.identifier) } ?? false
    }

    func readySignals(language: String?) async -> AsyncStream<Void> {
        let states = await setup.stateStream(of: Self.model)
        return AsyncStream { continuation in
            let task = Task {
                for await state in states where state == .ready { continuation.yield() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func identity(language: String?) async -> EngineModelIdentity {
        EngineModelIdentity(
            model: encoder.modelName,
            revision: await pinned()?.revision ?? Self.pinnedRevision,
            variant: encoder.fileName
        )
    }

    /// The language is only a label: one loaded model serves all. Another encoder is
    /// another model.
    func loadKey(language: String?) -> String { encoder.fileName }

    /// Core ML keeps what it made of a model for this device by the model's place and drops it when the
    /// model is written again or removed (WWDC23, session 10049). So the place and the file say whether
    /// it can have it. A removed model that is downloaded again is another file.
    func preparationKey() async -> String? {
        guard await availability(language: nil) == .ready, let folder = await setup.installedLocation(of: Self.model) else { return nil }
        var info = stat()
        guard lstat(folder.appending(path: encoder.fileName + "/coremldata.bin").path, &info) == 0 else { return nil }
        return "\(folder.path)|\(encoder.fileName)|\(info.st_ino)|\(info.st_mtimespec.tv_sec)"
    }

    /// The files are reserved until `unload`, or until a load that fails has really
    /// ended, also one the queue has given up on.
    func prepare(language: String?) async throws -> EngineCompute { try await prepare(language: language) { true } }

    func prepare(language: String?, mayLoad: @escaping @Sendable () async -> Bool) async throws -> EngineCompute {
        await unload()
        let variant = await pinned()?.variant
        guard variant == encoder.rawValue else {
            throw EngineFailure.loadFailed("The pinned model variant is \(variant ?? "unknown"), this engine needs \(encoder.rawValue)")
        }
        guard let files = await setup.reserve(Self.model) else {
            try Task.checkCancellation()
            throw EngineFailure.modelNotInstalled
        }
        do { loaded = (try await load(from: files.folder, mayLoad), files) } catch {
            await setup.release(files)
            throw error
        }
        await setup.finishedLoading(files)
        // Core ML does not report which units ran. `MLComputePlan` only gives the
        // devices it expects to use, per operation, before the run. That is not what
        // happened, so the actual units stay unknown.
        return EngineCompute(requested: FluidAudioRuntime.computeUnitsName, actual: nil)
    }

    private func load(from folder: URL, _ mayLoad: @Sendable () async -> Bool) async throws -> any LoadedParakeet {
        if let missing = Self.missingFile(in: folder, encoder: encoder) {
            throw EngineFailure.loadFailed("Missing model file: \(missing)")
        }
        if let unexpected = Self.unexpectedModel(in: folder, encoder: encoder) {
            throw EngineFailure.loadFailed("Unexpected model file: \(unexpected)")
        }
        // It takes up to a minute and cannot be stopped.
        guard await mayLoad() else { throw NotNow() }
        try Task.checkCancellation()
        do { return try await open(folder) } catch {
            throw EngineFailure.stopped(String(describing: error))
        }
    }

    static func missingFile(in folder: URL, encoder: ParakeetEncoder) -> String? {
        encoder.requiredFiles.first { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// A model beside the pinned ones. The store hashes only the files it pinned, so
    /// nobody has checked this one, and FluidAudio may open it.
    static func unexpectedModel(in folder: URL, encoder: ParakeetEncoder) -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().first { $0.lowercased().hasSuffix(".mlmodelc") && !encoder.requiredFiles.contains($0) }
    }

    func transcribe(_ window: AudioWindow) async throws -> EngineOutput {
        guard let model = loaded?.model else { throw EngineFailure.windowFailed("The model is not loaded.") }
        return EngineOutput(pieces: PieceAssembly.words(from: try await model.transcribe(window.samples)))
    }

    func unload() async {
        guard let loaded else { return }
        self.loaded = nil
        await loaded.model.release()
        await setup.release(loaded.files)
    }
}
