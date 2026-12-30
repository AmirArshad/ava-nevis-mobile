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
