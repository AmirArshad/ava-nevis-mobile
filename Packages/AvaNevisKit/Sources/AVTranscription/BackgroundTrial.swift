#if BACKGROUND_TRIAL
import AVCore
import Foundation

/// The transcription engines of the background trial. See `TrialEngine`.
public enum TranscriptionTrial {
    /// - Parameter samples: 16 kHz mono, one window of speech.
    public static func engines(
        models: any ModelSetupService, assets: AppleSpeechAssets, encoder: ParakeetEncoder, samples: @escaping @Sendable () async -> [Float]
    ) async -> [TrialEngine] {
        let environment = RunEnvironment.current()
        let speech = AppleSpeechEngine(assets: assets, environment: environment)
        let tiny = TinyASREngine(setup: models)
        return [
            await engine("Parakeet", ParakeetEngine(setup: models, encoder: encoder), languages: ["en"], samples),
            await engine("Apple Speech", speech, languages: ["en", "en-US", "en-GB"] + assets.supportedLanguages(), samples),
            await engine("TinyASR", tiny, languages: TinyASRLanguage.offered.map(\.language), samples),
        ]
    }

    /// How long the English model takes to load where the system has not seen it, and after that. The
    /// installed files are only copied, to a place of their own, and the copy goes at the end.
    public static func loads(models: any ModelSetupService, encoder: ParakeetEncoder, _ report: @Sendable (String, Double) async -> Void) async throws {
        guard let installed = await models.installedLocation(of: ParakeetEngine.model) else {
            struct NotInstalled: Error {}
            throw NotInstalled()
        }
        let copy = URL.cachesDirectory.appending(path: "load-trial", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: installed, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        for name in ["first", "second", "third"] {
            let engine = ParakeetEngine(setup: Copied(folder: copy, models: models), encoder: encoder), clock = ContinuousClock(), start = clock.now
            _ = try await engine.prepare(language: nil)
            await report("Load, \(name) time", (clock.now - start) / .seconds(1))
            let window = clock.now
            _ = try await engine.transcribe(AudioWindow(offset: 0, samples: (0..<30 * 16_000).map { Float($0 % 80) / 8_000 }, endsRecording: true))
            await report("30 seconds of sound, \(name) time", (clock.now - window) / .seconds(1))
            await engine.unload()
        }
    }

    /// The model at another place.
    private struct Copied: ModelSetupService {
        let folder: URL
        let models: any ModelSetupService
        func models() async -> [ModelDescriptor] { await models.models() }
        func state(of model: ModelID) async -> ModelSetupState { .ready }
        func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> { AsyncStream { $0.finish() } }
        func install(_ model: ModelID) async throws(ModelSetupError) {}
        func cancel(_ model: ModelID) async {}
        func remove(_ model: ModelID) async throws(ModelSetupError) {}
        func installedLocation(of model: ModelID) async -> URL? { folder }
        func reserve(_ model: ModelID) async -> ModelReservation? { ModelReservation(model: model, folder: folder) }
        func finishedLoading(_ reservation: ModelReservation) async {}
        func release(_ reservation: ModelReservation) async {}
    }

    private static func engine(
        _ name: String, _ engine: any TranscriptionEngine, languages: [String], _ samples: @escaping @Sendable () async -> [Float]
    ) async -> TrialEngine {
        var ready: String?
        for language in languages where ready == nil {
            if await engine.availability(language: language) == .ready { ready = language }
        }
        let language = ready
        return TrialEngine(
            name: language.map { "\(name) (\($0))" } ?? name,
            missing: { language == nil ? "not set up" : nil },
            load: { _ = try await engine.prepare(language: language) },
            round: {
                let output = try await engine.transcribe(AudioWindow(offset: 0, samples: await samples(), endsRecording: true))
                return output.pieces.map(\.text).joined(separator: " ")
            },
            close: { await engine.unload() }
        )
    }
}
#endif
