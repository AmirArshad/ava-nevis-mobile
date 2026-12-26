import Foundation

public struct WordTiming: Hashable, Codable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String

    public init(start: TimeInterval, end: TimeInterval, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct TranscriptSegment: Hashable, Codable, Sendable {
    /// Seconds from the start of the saved audio.
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    public var speaker: String?
    public var words: [WordTiming]?

    public init(start: TimeInterval, end: TimeInterval, text: String, speaker: String? = nil, words: [WordTiming]? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
        self.words = words
    }
}

/// What made a transcript. Shown with every transcript and stored with it:
/// the app never switches engine or model silently, and it records the compute
/// unit that actually ran, not only the one asked for.
public struct EngineRun: Hashable, Codable, Sendable {
    public var engine: EngineID
    /// For the user: "Apple Speech (on this iPhone)", "Parakeet v3".
    public var engineLabel: String
    /// The pinned model, for example `parakeet-tdt-0.6b-v3-coreml`. For Apple
    /// Speech, the locale of the system model.
    public var model: String
    /// The pinned revision of the model files. `nil` for system models, which
    /// iOS updates by itself.
    public var modelRevision: String?
    /// The compute units asked for (`all`, `cpuAndNeuralEngine`, `cpuOnly`…).
    public var requestedCompute: String?
    /// The compute units that ran, as far as the system reports them. `nil`
    /// means the system did not say; it never means "as requested".
    public var actualCompute: String?
    /// The hardware identifier of the device, for example `iPhone18,2`.
    public var deviceModel: String
    public var osVersion: String
    public var appVersion: String
    public var completedAt: Date

    public init(
        engine: EngineID,
        engineLabel: String,
        model: String,
        modelRevision: String? = nil,
        requestedCompute: String? = nil,
        actualCompute: String? = nil,
        deviceModel: String,
        osVersion: String,
        appVersion: String,
        completedAt: Date
    ) {
        self.engine = engine
        self.engineLabel = engineLabel
        self.model = model
        self.modelRevision = modelRevision
        self.requestedCompute = requestedCompute
        self.actualCompute = actualCompute
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.completedAt = completedAt
    }
}

public struct Transcript: Hashable, Codable, Sendable {
    public var segments: [TranscriptSegment]
    /// BCP 47 code of the spoken language when known (`en`, `de`, `fa`).
    public var language: String?
    /// Length of the audio that was transcribed.
    public var duration: TimeInterval
    public var engineRun: EngineRun

    public init(segments: [TranscriptSegment], language: String?, duration: TimeInterval, engineRun: EngineRun) {
        self.segments = segments
        self.language = language
        self.duration = duration
        self.engineRun = engineRun
    }

    /// The desktop's notice for a transcript without speech.
    public static let noSpeechNotice = "No speech transcribed."
}

/// The engine the user chose for a recording. Stored with the recording until
/// it has run, so recovery and retry use the same choice.
public struct TranscriptionRequest: Hashable, Codable, Sendable {
    public var engine: EngineID
    /// BCP 47 code. For Parakeet it is only a label: the model detects the
    /// language itself. For Apple Speech it selects the language model.
    public var language: String?
    /// The user's answer about a transcript that the new one would replace and
    /// that carries hand-made things. `nil`: nobody was asked. See `TranscriptHandwork`.
    public var replacement: ReplacementAnswer?

    public init(engine: EngineID, language: String? = nil, replacement: ReplacementAnswer? = nil) {
        self.engine = engine
        self.language = language
        self.replacement = replacement
    }
}

// MARK: - Transcribing again

/// What the user made by hand on the current transcript of a recording and a new
/// transcript cannot keep. A new transcript never inherits any of it by guessing.
public struct TranscriptHandwork: Hashable, Codable, Sendable {
    /// The names the user gave to speakers, in the order the speakers first
    /// speak ("Sara", "Robin"). Only names that label at least one line or that
    /// the record stores; never the engine's own labels ("Speaker 1").
    public var speakerNames: [String]
    /// The words of the transcript were changed after it was made, as far as the
    /// library can tell (the text no longer matches the hash stored with it).
    public var textEdited: Bool
    /// Names exactly this transcript in exactly this state. An answer counts
    /// only for the stamp it was given for.
    public var stamp: String

    public init(speakerNames: [String], textEdited: Bool, stamp: String) {
        self.speakerNames = speakerNames
        self.textEdited = textEdited
        self.stamp = stamp
    }

    /// Nothing hand-made: nothing to ask.
    public var isEmpty: Bool { speakerNames.isEmpty && !textEdited }
}

public enum ReplacedTranscriptChoice: String, CaseIterable, Hashable, Codable, Sendable {
    /// The old transcript, its timings and its speaker names stay as an older
    /// version of the recording.
    case keepAlongside
    /// The old transcript and what was made by hand on it are removed.
    case replace
}

/// The answer to "the names will be lost: keep the old transcript?", bound to
/// the transcript it was given about.
public struct ReplacementAnswer: Hashable, Codable, Sendable {
    public var choice: ReplacedTranscriptChoice
    /// `TranscriptHandwork.stamp` of what the user was shown.
    public var stamp: String

    public init(choice: ReplacedTranscriptChoice, stamp: String) {
        self.choice = choice
        self.stamp = stamp
    }
}

public struct TranscriptVersionID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// An older transcript of a recording, kept when the user chose so. It is never
/// the current one: a recording has exactly one current transcript.
public struct TranscriptVersion: Hashable, Identifiable, Sendable {
    public var id: TranscriptVersionID
    /// What made it. Its `completedAt` is the date the transcript was made.
    public var engineRun: EngineRun
    /// When it stopped being the current transcript.
    public var keptAt: Date
    /// The names the user gave to its speakers, as in `TranscriptHandwork`.
    public var speakerNames: [String]
    /// Its words were changed by hand, as in `TranscriptHandwork`.
    public var textEdited: Bool
    /// Its files can be read. A version whose file is missing is still listed.
    public var isReadable: Bool

    public init(id: TranscriptVersionID, engineRun: EngineRun, keptAt: Date, speakerNames: [String], textEdited: Bool, isReadable: Bool) {
        self.id = id
        self.engineRun = engineRun
        self.keptAt = keptAt
        self.speakerNames = speakerNames
        self.textEdited = textEdited
        self.isReadable = isReadable
    }
}

/// Formats seconds as the desktop does: `MM:SS`, or `HH:MM:SS` from one hour.
public func formatTranscriptTimestamp(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.isFinite ? seconds : 0))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%02d:%02d", minutes, secs)
}
