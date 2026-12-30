import Foundation

/// What does the work of a job. The order asks for it because not every engine may work while the
/// app is off screen; `OffScreenRules` in AVWork says which may.
public enum WorkEngine: String, CaseIterable, Hashable, Sendable {
    case parakeet, tinyASR, appleSpeech
    case communityOne, nemotron
    case appleSummary, bonsai, gemma

    public init?(_ engine: EngineID) {
        switch engine {
        case .parakeetV3: self = .parakeet
        case .tinyASR: self = .tinyASR
        case .appleSpeech: self = .appleSpeech
        default: return nil
        }
    }
}
