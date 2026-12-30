import AVCore
import Foundation

/// Finds out who speaks when in one audio file.
protocol SpeakerEngine: Sendable {
    /// What is stored about a run.
    var model: String { get }
    var requestedCompute: String { get }
    func revision() async -> String
    /// Whether everything it needs is on the device: `ready`, `checking` or `missing`. Never waits for a check.
    func readiness() async -> WorkReadiness
    /// The present one first, and then each that can be another.
    func changes() async -> AsyncStream<WorkReadiness>

    /// Loads the model, reads the audio in pieces and lets go of both before it returns. It
    /// stops soon after its task is cancelled. Empty when nobody speaks.
    /// - Parameter speakers: how many there are; `nil` when it should find out.
    /// - Parameter phrases: where the transcript has something said without a pause. Each is
    ///   checked by its voice; empty when that is not known.
    /// - Parameter progress: between 0 and 1, never backwards.
    func turns(
        in audio: URL, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn]
}

enum SpeakerEngineError: Error, Hashable, LocalizedError {
    case notInstalled
    case missingFile(String)
    case damagedParameters
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "The speaker models are not on this device."
        case .missingFile, .damagedParameters: "The speaker models are incomplete. Remove them in Settings and download them again."
        case .failed(let text): text
        }
    }
}
