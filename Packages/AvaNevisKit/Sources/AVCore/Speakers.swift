import Foundation

// Speakers as the rest of the app sees them. AVSpeakers finds out on the device who
// speaks when, AVLibrary puts that on the transcript in the desktop's files.
//
// Nothing here carries what a voice sounds like: only times and numbers leave the engine,
// and nobody is recognised across recordings.

/// A stretch in which one voice speaks. Stretches of different voices can overlap.
public struct SpeakerTurn: Hashable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval
    /// Tells the voices of one run apart and means nothing beyond it.
    public var voice: Int

    public init(start: TimeInterval, end: TimeInterval, voice: Int) {
        self.start = start
        self.end = end
        self.voice = voice
    }
}

/// What a run took and what it ran on, kept with its result.
public struct SpeakerRunFacts: Hashable, Sendable {
    /// The engine and its model, for example `fluidaudio-speaker-diarization-community-1`.
    public var model: String
    public var modelRevision: String
    public var requestedCompute: String
    /// The number of speakers that was asked for. `nil`: found by the engine.
    public var requestedSpeakers: Int?
    public var device: SummaryDevice
    /// Of work, without the time it waited.
    public var seconds: TimeInterval
    public var completedAt: Date

    public init(
        model: String, modelRevision: String, requestedCompute: String, requestedSpeakers: Int?, device: SummaryDevice,
        seconds: TimeInterval, completedAt: Date
    ) {
        self.model = model
        self.modelRevision = modelRevision
        self.requestedCompute = requestedCompute
        self.requestedSpeakers = requestedSpeakers
        self.device = device
        self.seconds = seconds
        self.completedAt = completedAt
    }
}

/// Who speaks when, on its way into the library. It carries no words: the library labels the
/// words it has, and so cannot be handed other ones.
public struct FoundSpeakers: Hashable, Sendable {
    /// Empty when nobody speaks.
    public var turns: [SpeakerTurn]
    /// `SpeakerSource.hash` of the transcript the run was started for.
    public var sourceHash: String
    public var facts: SpeakerRunFacts
    /// The job that found them. Kept with the result, so that it is known to be done.
    public var job: WorkJobID

    public init(job: WorkJobID, turns: [SpeakerTurn], sourceHash: String, facts: SpeakerRunFacts) {
        self.job = job
        self.turns = turns
        self.sourceHash = sourceHash
        self.facts = facts
    }
}

public struct SpeakerSource: Hashable, Sendable {
    public var audio: URL
    /// The desktop's hash of the transcript.
    public var hash: String
    /// Where something is said without a pause, in order. Empty when the transcript does not
    /// know the times of its words.
    public var phrases: [Range<TimeInterval>]

    public init(audio: URL, hash: String, phrases: [Range<TimeInterval>] = []) {
        self.audio = audio
        self.hash = hash
        self.phrases = phrases
    }
}

/// One speaker of a transcript.
public struct RecordingSpeaker: Hashable, Identifiable, Sendable {
    /// The label in the file, for example `Speaker 1`. It never changes with the name.
    public var label: String
    /// What the user called them.
    public var name: String?
    /// A stretch to listen to. `nil` when the transcript has no times.
    public var sample: ClosedRange<TimeInterval>?
    /// A label another program wrote may not be one that can carry a name.
    public var canBeNamed: Bool

    public var id: String { label }

    public init(label: String, name: String? = nil, sample: ClosedRange<TimeInterval>? = nil, canBeNamed: Bool = true) {
        self.label = label
        self.name = name
        self.sample = sample
        self.canBeNamed = canBeNamed
    }

    public static let longestName = 64
}

/// What the current transcript of a recording says about its speakers.
public struct RecordingSpeakers: Hashable, Sendable {
    /// In the order they first speak.
    public var speakers: [RecordingSpeaker]
    /// The label of each segment of `RecordingLibrary.transcript(for:)`, in its order.
    public var lines: [String?]
    /// The desktop's hash of the transcript this is about.
    public var hash: String
    /// The names the user gave, bound to the transcript as it is now.
    public var handwork: TranscriptHandwork
    /// `nil` when nobody looked for speakers, or only the labels in the text say so.
    public var result: Result?

    public struct Result: Hashable, Sendable {
        /// As it is stored. This app's own begins with `SpeakerEngineName.prefix`.
        public var model: String
        public var speakerCount: Int
        public var completedAt: Date?

        public init(model: String, speakerCount: Int, completedAt: Date?) {
            self.model = model
            self.speakerCount = speakerCount
            self.completedAt = completedAt
        }
    }

    public init(speakers: [RecordingSpeaker], lines: [String?], hash: String, handwork: TranscriptHandwork, result: Result?) {
        self.speakers = speakers
        self.lines = lines
        self.hash = hash
        self.handwork = handwork
        self.result = result
    }
}

/// How the engine of this app is told apart from the desktop's.
public enum SpeakerEngineName {
    static let prefix = "fluidaudio-"
    public static let model = prefix + "speaker-diarization-community-1"
    public static let nemotron = prefix + "nemotron-3-diarization-s32"

    /// Whether this app found the speakers. Everything else came from the desktop app.
    public static func isOwn(_ model: String) -> Bool { model.hasPrefix(prefix) }

    /// For people. `nil` for an engine this version does not know.
    public static func label(_ model: String) -> String? {
        model == nemotron ? "Nemotron 3" : isOwn(model) ? "FluidAudio" : model.hasPrefix("speakrs-") ? "Speakrs" : nil
    }

    /// The most people a model can tell apart. Above that it gives several of them one label,
    /// without a sign. `nil` when it has no such limit, or this version does not know it.
    public static func mostSpeakers(_ model: String) -> Int? { model == nemotron ? 8 : nil }
}

public enum SpeakerSaveError: Error, Hashable, Sendable {
    case transcriptChanged
    /// The transcript has no times, or is written in a way that cannot be labelled without
    /// losing something in it.
    case notLabelable
    /// There is no such speaker, or it cannot carry a name.
    case noSuchSpeaker
}

/// Where speakers are kept. Every change is all or nothing, also across a crash, and never
/// changes a word of the transcript.
public protocol SpeakerLibrary: Sendable {
    /// `nil` without a transcript.
    func speakers(for id: RecordingID) async throws -> RecordingSpeakers?

    /// What a run needs. `nil` without a transcript. Throws `notLabelable` when a result could
    /// not be put on this transcript.
    func speakerSource(for id: RecordingID) async throws -> SpeakerSource?

    /// The hash of `speakerSource`, with the same answers and errors, for who needs nothing else
    /// of it. The timings of a long recording take a while to read.
    func speakerSourceHash(for id: RecordingID) async throws -> String?

    /// Labels the lines, and splits a line where the speaker changes. Labels of an earlier run
    /// are replaced. Words nobody can be sure about get no label, and a transcript with one
    /// speaker gets none at all.
    ///
    /// Names the user gave are never carried over. While there are any, `answer` must be there
    /// and carry the stamp of `RecordingSpeakers.handwork`; otherwise this throws
    /// `LibraryError.replacementNotAnswered`. With `.keepAlongside` the transcript as it was
    /// stays as an older version.
    ///
    /// Throws `transcriptChanged` when the transcript is no longer the one the run was started for.
    /// Saving the result of the same job again changes nothing.
    func saveSpeakers(_ found: FoundSpeakers, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws

    /// Whether the speakers that the recording has now are the ones this job found.
    func speakersAreSaved(by job: WorkJobID, for id: RecordingID) async throws -> Bool

    /// An empty name takes the name away. Two speakers can have the same name.
    /// - Parameter hash: of the transcript the user was looking at.
    func nameSpeaker(_ label: String, _ name: String, transcriptHash hash: String, for id: RecordingID) async throws

    /// Takes labels and names off the transcript. The words, the times and the audio stay.
    /// - Parameter stamp: of the `handwork` the user agreed to lose.
    func removeSpeakers(from id: RecordingID, stamp: String) async throws
}

extension SpeakerLibrary {
    public func speakerSourceHash(for id: RecordingID) async throws -> String? {
        try await speakerSource(for: id)?.hash
    }
}

// MARK: - The work

public enum SpeakerAvailability: Hashable, Sendable {
    case ready
    /// The model must be downloaded first.
    case needsSetup
}

public enum SpeakerFailure: Error, Hashable, Sendable {
    case noTranscript
    /// The transcript was changed or replaced while the speakers were looked for.
    case transcriptChanged
    case notLabelable
    /// The model did not load or stopped. A sentence for people.
    case engine(String)
    /// Reading or saving failed. A sentence for people.
    case storage(String)
}

public enum SpeakerWaitReason: Hashable, Sendable {
    /// The transcription of the same recording.
    case transcript
    /// The transcription of another recording.
    case transcription
    case summary
    /// The speakers of another recording.
    case speakers
    /// A recording is running, and it always goes first.
    case recording
    /// The app left the screen. The work starts again when the user returns.
    case appNotActive
    /// The model is not on this device. The work starts once it is.
    case needsSetup
    case deviceTooHot
    case lowMemory
    /// By hand. Only the person goes on with it.
    case paused
}

public enum SpeakerJobState: Hashable, Sendable {
    case waiting(SpeakerWaitReason)
    case preparing
    /// Between 0 and 1.
    case running(fraction: Double)
    case saving
    case completed
    case failed(SpeakerFailure)
}

public struct SpeakerJobUpdate: Hashable, Sendable {
    public var recordingID: RecordingID
    /// `nil` when there is no job any more, because it was cancelled or nobody wants it.
    public var state: SpeakerJobState?

    public init(recordingID: RecordingID, state: SpeakerJobState?) {
        self.recordingID = recordingID
        self.state = state
    }
}

public struct SpeakerRequest: Hashable, Sendable {
    /// `nil`: the engine finds the number itself.
    public var speakers: Int?
    /// About names on the transcript as it is. See `SpeakerLibrary.saveSpeakers`.
    public var replacement: ReplacementAnswer?
    /// It follows the download of the model. It ends without a word when there is nothing for it to
    /// label any more, and with `SpeakerService.dropAfterSetup`.
    public var isAfterSetup: Bool
    /// The model whose setup it follows.
    public var setupOf: ModelID?

    /// What can be asked for.
    public static let choices = 2...9

    public init(speakers: Int? = nil, replacement: ReplacementAnswer? = nil, isAfterSetup: Bool = false, setupOf: ModelID? = nil) {
        self.speakers = speakers
        self.replacement = replacement
        self.isAfterSetup = isAfterSetup
        self.setupOf = setupOf
    }
}

/// Finds speakers on this device, one recording at a time. A job is on disk before anything is
/// done, and goes on after the app was closed.
public protocol SpeakerService: Sendable {
    func availability() async -> SpeakerAvailability
    /// Asking again for a recording whose speakers are being found changes nothing, except which
    /// setup it follows. Without the model the job waits until there is one.
    func start(_ id: RecordingID, _ request: SpeakerRequest) async
    /// Whether a new transcript without speakers gets them unasked, when the model is set up.
    /// Switched off, what waits unasked is dropped and what runs is finished. What somebody asked
    /// for goes on. Until it is told, nothing starts by itself and nothing is dropped.
    func setAutomatic(_ isOn: Bool) async
    /// The model for every run from now on, by the ID of its download. One that is under way ends
    /// with the one it began with. `nil`: nobody has chosen one, and nothing starts. Until it is
    /// told, everything waits.
    func setModel(_ model: ModelID?) async
    /// Nothing is saved. The transcript stays as it was.
    func cancel(_ id: RecordingID) async
    /// The setup of these models came to nothing: what was to follow it and has not begun is
    /// dropped. What follows another model, or was asked for in another way, stays.
    func dropAfterSetup(of models: [ModelID]) async
    func jobState(for id: RecordingID) async -> SpeakerJobState?
    /// The state of every job the service knows, read in one step, also of a recording that
    /// the library cannot read now. One without a job is not in it.
    func jobStates() async -> [RecordingID: SpeakerJobState]
    /// A new stream for each caller.
    func jobUpdates() async -> AsyncStream<SpeakerJobUpdate>
}

// MARK: - In the order of all model work

public extension SpeakerFailure {
    /// As it is kept with the job.
    func kept(technical: String? = nil) -> WorkFailure {
        let (code, message) = switch self {
        case .noTranscript: ("SPEAKERS_NO_TRANSCRIPT", "This recording has no transcript.")
        case .transcriptChanged: ("SPEAKERS_TRANSCRIPT_CHANGED", "The transcript or speaker names changed while finding speakers.")
        case .notLabelable:
            ("SPEAKERS_NOT_LABELABLE", "Can’t add speakers. This transcript has no timestamps or uses another format.")
        case .engine(let reason): ("SPEAKERS_ENGINE", reason)
        case .storage(let reason): ("SPEAKERS_STORAGE", reason)
        }
        return WorkFailure(code: code, message: message, technical: technical, remedy: .retry)
    }

    init(_ kept: WorkFailure) {
        self = switch kept.code {
        case "SPEAKERS_NO_TRANSCRIPT": .noTranscript
        case "SPEAKERS_TRANSCRIPT_CHANGED": .transcriptChanged
        case "SPEAKERS_NOT_LABELABLE": .notLabelable
        case "SPEAKERS_ENGINE": .engine(kept.message ?? "")
        // Also what the order itself says.
        default: .storage(kept.message ?? "")
        }
    }
}

public extension SpeakerJobState {
    /// - Parameter runs: the kind of the job that has the device now.
    init(_ job: WorkJob, runs: WorkKind?) {
        self = switch job.state {
        case .preparing: .preparing
        case .running(let fraction): .running(fraction: fraction ?? 0)
        case .saving: .saving
        case .failed(let failure): .failed(SpeakerFailure(failure))
        case .waiting(let wait):
            switch wait {
            case .recording: .waiting(.recording)
            case .tooHot: .waiting(.deviceTooHot)
            case .lowMemory: .waiting(.lowMemory)
            case .paused: .waiting(.paused)
            case .needs: .waiting(.transcript)
            case .needsModel: .waiting(.needsSetup)
            case .lowPower, .leftApp, .endedBySystem: .waiting(.appNotActive)
            case .checkingModel: .preparing
            case .turn:
                switch runs {
                case .transcription?: .waiting(.transcription)
                case .speakers?: .waiting(.speakers)
                case .summary?: .waiting(.summary)
                case nil: .preparing
                }
            }
        }
    }
}
