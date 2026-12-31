import AVCore
import Foundation

// The seam between the queue and a speech model. An engine turns one short
// window of audio into timed pieces of text. Everything else (jobs, windows,
// stitching, checkpoints, retries, honesty about what ran) is the queue's, and is
// tested with a scripted engine.

/// The smallest timed unit an engine returns: a word where the language writes
/// spaces between words, otherwise a few characters.
struct TimedPiece: Hashable, Codable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    /// Whether a space separates it from the piece before. False for Chinese and
    /// Japanese text.
    var spaceBefore: Bool = true

    // Short keys: a checkpoint holds thousands of these.
    private enum CodingKeys: String, CodingKey {
        case start = "s", end = "e", text = "t", spaceBefore = "b"
    }
}

/// One window of audio for an engine: 16 kHz mono, -1...1.
struct AudioWindow: Hashable, Sendable {
    static let sampleRate = 16_000

    /// Where `samples` begins in the recording, in seconds.
    var offset: TimeInterval
    var samples: [Float]
    /// Whether the recording ends with them. Otherwise the end is only the edge of a window.
    var endsRecording = false

    var duration: TimeInterval { Double(samples.count) / Double(Self.sampleRate) }
}

struct EngineOutput: Hashable, Sendable {
    /// In time order, relative to the start of the window's samples.
    var pieces: [TimedPiece]
}

/// Which model an engine runs for a language. Known without loading it.
struct EngineModelIdentity: Hashable, Codable, Sendable {
    /// For `EngineRun.model`.
    var model: String
    /// For `EngineRun.modelRevision`. `nil` for a system model.
    var revision: String?
    /// Anything else that changes the output, for example the system version of
    /// a system model. A checkpoint made under another value is not continued.
    var variant: String = ""
}

struct EngineCompute: Hashable, Codable, Sendable {
    var requested: String?
    /// Only what the system reports. `nil` when it does not say.
    var actual: String?
}

enum EngineFailure: Error, Hashable, Sendable {
    /// The model is not installed (any more). The job waits for setup.
    case modelNotInstalled
    case loadFailed(String)
    case windowFailed(String)
    /// The system's own part of the engine failed, while it loaded or worked. The others are about the
    /// files, the language or the answer.
    case stopped(String)

    /// Whether the system can have caused it by taking the engine away from an app that was left. An
    /// error that is not one of these comes straight from the system.
    static func canComeFromLeaving(_ error: any Error) -> Bool {
        guard let error = error as? EngineFailure else { return true }
        if case .stopped = error { return true }
        return false
    }
}

protocol TranscriptionEngine: Sendable {
    var id: EngineID { get }
    /// For `EngineRun.engineLabel`.
    var label: String { get }
    /// Whether the pieces are finer than a phrase, so that segments may carry
    /// word timings.
    var hasWordTimings: Bool { get }
    /// Whether it hears quiet speech brought nearer to the loud speech around it
    /// (`EvenedSound`), and not the recording as it is.
    var hearsEvenedSound: Bool { get }

    func descriptor() async -> EngineDescriptor

    /// Must be free of side effects: it never starts a download.
    func availability(language: String?) async -> EngineAvailability

    /// The catalogue model for `language`, installed or not.
    func requiredModel(language: String?) async -> ModelID?

    /// Yields each time the model for `language` becomes ready to use, and at once
    /// when it already is: the caller asked before it could listen.
    func readySignals(language: String?) async -> AsyncStream<Void>

    func identity(language: String?) async -> EngineModelIdentity

    /// Two languages with the same key share one loaded model.
    func loadKey(language: String?) async -> String

    /// Names the model as it lies on this device, if the system prepares it before its first use and
    /// keeps that. `nil`: nothing is gained by loading it early, or it is not there.
    func preparationKey() async -> String?

    /// Loads the model. Called before `transcribe`, and again after `unload`.
    func prepare(language: String?) async throws -> EngineCompute

    /// - Parameter mayLoad: Asked right before the load, which takes long and cannot be stopped. A check
    ///   of the files can come before it, and meanwhile a recording may have begun or the app been left.
    ///   Without its yes this throws `NotNow`, and nothing is loaded.
    func prepare(language: String?, mayLoad: @escaping @Sendable () async -> Bool) async throws -> EngineCompute

    /// May be cancelled; an engine that cannot stop early just finishes the window.
    func transcribe(_ window: AudioWindow) async throws -> EngineOutput

    /// Frees the model. Safe to call at any time, also when nothing is loaded.
    func unload() async
}

extension TranscriptionEngine {
    func requiredModel(language: String?) async -> ModelID? { await descriptor().requiredModel }
    func preparationKey() async -> String? { nil }
    /// For an engine with no check of its own before the load.
    func prepare(language: String?, mayLoad: @escaping @Sendable () async -> Bool) async throws -> EngineCompute {
        guard await mayLoad() else { throw NotNow() }
        return try await prepare(language: language)
    }
}

/// What must come before the load does: a recording, or that the app was left.
struct NotNow: Error {}
