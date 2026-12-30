import Foundation

// Summaries as the rest of the app sees them. AVSummaries implements
// `SummaryService`, AVLibrary stores what it makes in the desktop's files.

/// One entry of a part of a summary: a key point, a next step, a question.
public struct SummaryItem: Codable, Hashable, Sendable {
    /// A few words. `nil` in parts whose entries are one sentence.
    public var title: String?
    public var text: String
    public var owner: String?
    /// The day or date that was said, in the words of the recording.
    public var due: String?
    /// Who said it or what kind of entry it is, in some formats of the desktop.
    public var note: String?
    /// Where in the recording it was said.
    public var times: [TimeInterval]

    public init(title: String? = nil, text: String, owner: String? = nil, due: String? = nil, note: String? = nil, times: [TimeInterval] = []) {
        self.title = title
        self.text = text
        self.owner = owner
        self.due = due
        self.note = note
        self.times = times
    }
}

/// A part of a summary. `key` is the desktop's name of the part (`key_points`,
/// `next_steps`); a summary the desktop made in another format has other ones.
public struct SummarySection: Codable, Hashable, Identifiable, Sendable {
    public static let keyPoints = "key_points"
    public static let outcomes = "outcomes_and_takeaways"
    public static let nextSteps = "next_steps"
    public static let openQuestions = "open_questions"

    public var key: String
    public var items: [SummaryItem]
    public var id: String { key }

    public init(key: String, items: [SummaryItem]) {
        self.key = key
        self.items = items
    }
}

public struct SummaryText: Codable, Hashable, Sendable {
    public var overview: String
    /// Without the empty ones.
    public var sections: [SummarySection]

    public init(overview: String, sections: [SummarySection]) {
        self.overview = overview
        self.sections = sections
    }
}

/// A stretch of a recording, in seconds.
public struct SummaryRange: Codable, Hashable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

/// The device a summary was made on, as far as the file says it.
public struct SummaryDevice: Hashable, Sendable {
    /// The hardware identifier, for example `iPhone18,2`.
    public var model: String
    /// "iPhone", "iPad".
    public var name: String
    public var osVersion: String
    public var appVersion: String

    public init(model: String, name: String, osVersion: String, appVersion: String) {
        self.model = model
        self.name = name
        self.osVersion = osVersion
        self.appVersion = appVersion
    }
}

/// What a run took, kept with its summary.
public struct SummaryRunFacts: Codable, Hashable, Sendable {
    /// Of work, without the time it waited or was paused.
    public var seconds: TimeInterval
    /// How many pieces of the transcript were summarised.
    public var pieces: Int
    /// How often the pieces were brought together.
    public var merges: Int
    /// How often a piece was split because the model did not take it whole.
    public var splits: Int
    /// How often the same piece was asked for again.
    public var retries: Int
    /// The room of the model, in its own units.
    public var contextTokens: Int?

    public init(seconds: TimeInterval = 0, pieces: Int = 0, merges: Int = 0, splits: Int = 0, retries: Int = 0, contextTokens: Int? = nil) {
        self.seconds = seconds
        self.pieces = pieces
        self.merges = merges
        self.splits = splits
        self.retries = retries
        self.contextTokens = contextTokens
    }
}

/// Names one saved summary of a recording.
public struct SummaryID: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

/// A summary as it is saved.
public struct RecordingSummary: Hashable, Identifiable, Sendable {
    public var id: SummaryID
    /// `nil` when its file is missing or cannot be read.
    public var text: SummaryText?
    /// The name of the model that made it.
    public var model: String
    /// `nil` for a summary made by the desktop app, which does not say its device.
    public var device: SummaryDevice?
    public var madeAt: Date?
    /// The transcript was changed or replaced since.
    public var isOutdated: Bool
    /// What the model did not summarise.
    public var missing: [SummaryRange]
    /// Parts of the text may be in another language than asked for.
    public var languageIsUnsure: Bool
    /// `nil` for one that does not say it, as the desktop's early ones, or that this app does not know.
    public var format: SummaryFormat?
    /// Who wrote it, for one this app made. `nil` for any other, the desktop's among them.
    public var writer: SummaryWriter?

    public var isFromDesktop: Bool { device == nil }

    public init(
        id: SummaryID, text: SummaryText?, model: String, device: SummaryDevice?, madeAt: Date?, isOutdated: Bool = false,
        missing: [SummaryRange] = [], languageIsUnsure: Bool = false, format: SummaryFormat? = nil, writer: SummaryWriter? = nil
    ) {
        self.id = id
        self.text = text
        self.model = model
        self.device = device
        self.madeAt = madeAt
        self.isOutdated = isOutdated
        self.missing = missing
        self.languageIsUnsure = languageIsUnsure
        self.format = format
        self.writer = writer
    }
}

/// The transcript a summary is made from, bound by `hash` to exactly this text.
public struct SummarySource: Hashable, Sendable {
    /// With the names the user gave to speakers.
    public var segments: [TranscriptSegment]
    /// What the transcript says about its language.
    public var language: String?
    /// The desktop's hash of the transcript.
    public var hash: String
    /// The desktop's hash of the speaker names; empty without names.
    public var speakerNamesHash: String
    /// The slug of the recording's tag at that time.
    public var tag: String?

    public init(segments: [TranscriptSegment], language: String?, hash: String, speakerNamesHash: String = "", tag: String? = nil) {
        self.segments = segments
        self.language = language
        self.hash = hash
        self.speakerNamesHash = speakerNamesHash
        self.tag = tag
    }
}

/// A finished summary on its way into the library.
public struct FinishedSummary: Hashable, Sendable {
    /// The job that made it. Its files are named after it, so that it is known to be done.
    public var job: WorkJobID
    public var text: SummaryText
    public var source: SummarySource
    public var format: SummaryFormat
    /// The slug of the recording's tag when the summary was asked for. It can be another one than the format's.
    public var tag: String?
    /// The language it is written in.
    public var language: String
    public var languageIsUnsure: Bool
    public var model: String
    /// The downloaded model that wrote it. `nil`: the system's own.
    public var modelID: ModelID?
    public var device: SummaryDevice
    public var madeAt: Date
    public var missing: [SummaryRange]
    public var facts: SummaryRunFacts

    public init(
        job: WorkJobID, text: SummaryText, source: SummarySource, format: SummaryFormat = .other, tag: String? = nil, language: String, languageIsUnsure: Bool, model: String, modelID: ModelID? = nil, device: SummaryDevice,
        madeAt: Date, missing: [SummaryRange], facts: SummaryRunFacts
    ) {
        self.job = job
        self.text = text
        self.source = source
        self.format = format
        self.tag = tag
        self.language = language
        self.languageIsUnsure = languageIsUnsure
        self.model = model
        self.modelID = modelID
        self.device = device
        self.madeAt = madeAt
        self.missing = missing
        self.facts = facts
    }
}

/// Where summaries are kept.
public protocol SummaryLibrary: Sendable {
    /// The saved summaries of a recording, the current one first. One made here and one
    /// made by the desktop are kept side by side.
    func summaries(for id: RecordingID) async throws -> [RecordingSummary]

    /// The transcript to summarise as it is now. `nil` without a transcript.
    func summarySource(for id: RecordingID) async throws -> SummarySource?

    /// Saves both files of the summary and then, with one metadata write, makes it the
    /// current one. When this throws, everything is as it was. Saving the summary of the same
    /// job again changes nothing.
    ///
    /// Throws `SummarySaveError.transcriptChanged` when the transcript is no longer the one
    /// the summary was made from.
    /// - Parameter replaced: the one that a person agreed to replace. It goes if it is still there
    ///   and this app made it. Every other one stays beside the new one.
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID, replacing replaced: SummaryID?) async throws

    /// Whether the summary that this job made is there.
    func summaryIsSaved(by job: WorkJobID, for id: RecordingID) async throws -> Bool

    /// Removes one summary permanently, with its files. The others stay.
    func deleteSummary(_ summary: SummaryID, for id: RecordingID) async throws

    /// Writes the summary as text into the Exports folder and returns the file.
    func exportSummary(_ summary: SummaryID, for id: RecordingID) async throws -> URL

    /// The same text without Markdown. Writes no file.
    func plainSummary(_ summary: SummaryID, for id: RecordingID) async throws -> String
}

public extension SummaryLibrary {
    func plainSummary(_ summary: SummaryID, for id: RecordingID) async throws -> String { throw SummarySaveError.notFound }
}

public enum SummarySaveError: Error, Hashable, Sendable {
    case transcriptChanged
    /// The summary is no longer there, or cannot be read.
    case notFound
}

/// Who writes a summary. Chosen in Settings, and never changed without a tap.
public enum SummaryWriter: Hashable, Sendable {
    /// The model of the system.
    case apple
    /// One the user has downloaded.
    case downloaded(ModelID)

    /// As it is kept in the settings.
    public var stored: String {
        switch self {
        case .apple: "apple"
        case .downloaded(let id): id.rawValue
        }
    }

    public init(stored: String?) {
        self = switch stored {
        case nil, "", "apple": .apple
        case let id?: .downloaded(ModelID(rawValue: id))
        }
    }

    public var downloadedModel: ModelID? { if case .downloaded(let id) = self { id } else { nil } }
}

/// Whether the downloaded models are offered on this device.
public enum SummaryModelFit: Hashable, Sendable {
    case fits
    case tooLittleMemory
    /// The memory could not be read. Not the same as `fits`: nothing is offered.
    case unknown

    /// Devices sold with 12 GB report somewhat less, those with 8 GB far less.
    public static let leastMemory: UInt64 = 11_000_000_000

    public init(memory: UInt64?) {
        self = switch memory {
        case nil, 0: .unknown
        case let bytes?: bytes >= Self.leastMemory ? .fits : .tooLittleMemory
        }
    }

    public static var thisDevice: SummaryModelFit { SummaryModelFit(memory: ProcessInfo.processInfo.physicalMemory) }
}

/// Whether a transcript can be summarised on this device right now.
public enum SummaryAvailability: Hashable, Sendable {
    case ready
    /// The device cannot run the system's model.
    case deviceNotEligible
    /// Apple Intelligence is off in Settings.
    case turnedOff
    /// The system is still getting its model ready.
    case notReady
    /// A downloaded model is chosen and its files are not, or no longer, there.
    case needsSetup
    /// This device has too little memory for the downloaded model.
    case tooLittleMemory
    /// The model does not have this language. A code such as `fa`.
    case unsupportedLanguage(String)
    /// Hardly anything was said.
    case tooLittleSpeech
}

public enum SummaryFailure: Error, Hashable, Sendable {
    case noTranscript
    /// Something the summary needs was not, or is no longer, there.
    case unavailable(SummaryAvailability)
    /// The model took no part of the transcript.
    case refused
    /// The system stopped the model for a while.
    case busy
    /// The transcript was changed while the summary was made.
    case transcriptChanged
    /// The answer of the model could not be used.
    case unusable
    /// The files of the model are right, and it did not come into memory.
    case notLoaded
    /// Reading or saving failed. A sentence for people.
    case storage(String)
}

public enum SummaryWaitReason: Hashable, Sendable {
    /// A transcription, or the summary of another recording, holds the device.
    case deviceBusy
    /// A recording is running, and it always goes first.
    case recording
    /// The app left the screen. The summary goes on when the user returns.
    case appNotActive
    /// The device is so hot that the system would soon stop the app.
    case deviceTooHot
    /// The transcription of the same recording.
    case transcript
    /// The speakers of the same recording.
    case speakers
    /// The model is not on this device, or not ready. The summary is made once it is.
    case needsSetup
    case lowMemory
    /// By hand. Only the person goes on with it.
    case paused
}

public enum SummaryJobState: Hashable, Sendable {
    case waiting(SummaryWaitReason)
    /// The transcript is read and measured.
    case preparing
    /// `piece` counts from 1. After the last piece they are brought together.
    case running(piece: Int, of: Int)
    case saving
    case completed
    case failed(SummaryFailure)
}

public struct SummaryJobUpdate: Hashable, Sendable {
    public var recordingID: RecordingID
    /// `nil` when there is no job any more, because it was cancelled.
    public var state: SummaryJobState?

    public init(recordingID: RecordingID, state: SummaryJobState?) {
        self.recordingID = recordingID
        self.state = state
    }
}

/// What was asked for.
public struct SummaryRequest: Hashable, Sendable {
    public var writer: SummaryWriter
    /// `nil` for the one that goes with the recording's tag when the work begins.
    public var format: SummaryFormat?
    /// The summary that the person saw when they agreed to replace it.
    public var replaces: SummaryID?

    public init(writer: SummaryWriter, format: SummaryFormat? = nil, replaces: SummaryID? = nil) {
        self.writer = writer
        self.format = format
        self.replaces = replaces
    }
}

/// Makes summaries on this device, one at a time, and only when asked to. A job is on disk before
/// anything is done, and goes on after the app was closed.
public protocol SummaryService: Sendable {
    func availability(for id: RecordingID, with writer: SummaryWriter) async -> SummaryAvailability
    /// Asking again for a recording whose summary is being made changes nothing, also with
    /// another model or format. Without the model the job waits until there is one.
    func start(_ id: RecordingID, _ request: SummaryRequest) async
    /// Of the job that is not finished, or that failed last. Also after a restart.
    func request(for id: RecordingID) async -> SummaryRequest?
    /// What was made so far is dropped. An earlier summary stays.
    func cancel(_ id: RecordingID) async
    func jobState(for id: RecordingID) async -> SummaryJobState?
    /// The state of every job the service knows, read in one step, also of a recording that
    /// the library cannot read now. One without a job is not in it.
    func jobStates() async -> [RecordingID: SummaryJobState]
    /// A new stream for each caller.
    func jobUpdates() async -> AsyncStream<SummaryJobUpdate>
}

// MARK: - In the order of all model work

public extension WorkRequest {
    init(_ request: SummaryRequest) {
        self.init(writer: request.writer.stored, format: request.format?.rawValue, replaces: request.replaces?.rawValue)
    }
}

public extension SummaryRequest {
    init(_ kept: WorkRequest) {
        self.init(
            writer: SummaryWriter(stored: kept.writer), format: kept.format.flatMap(SummaryFormat.init(rawValue:)),
            replaces: kept.replaces.map(SummaryID.init(rawValue:))
        )
    }
}

public extension SummaryFailure {
    private static let language = "SUMMARY_LANGUAGE_"

    /// As it is kept with the job.
    /// - Parameters:
    ///   - writer: the name of who was asked, for people.
    ///   - device: "iPhone", "iPad".
    func kept(writer name: String, model: ModelID?, device: String, technical: String? = nil) -> WorkFailure {
        let (code, message, canRetry) = switch self {
        case .noTranscript: ("SUMMARY_NO_TRANSCRIPT", "This recording has no transcript.", true)
        case .refused: ("SUMMARY_REFUSED", "\(name) declined to summarise this recording.", true)
        case .busy: ("SUMMARY_BUSY", "\(name) is busy. Try again later.", true)
        case .transcriptChanged: ("SUMMARY_TRANSCRIPT_CHANGED", "The transcript changed while the summary was being made.", true)
        case .unusable: ("SUMMARY_UNUSABLE", "\(name) didn’t return a usable summary.", true)
        case .notLoaded: ("SUMMARY_NOT_LOADED", "\(name) couldn’t be loaded. Close other apps and try again.", true)
        case .storage(let reason): ("SUMMARY_STORAGE", reason, true)
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: ("SUMMARY_NOT_ELIGIBLE", "This \(device) can’t run Apple Intelligence.", false)
            case .tooLittleMemory: ("SUMMARY_TOO_LITTLE_MEMORY", "This \(device) doesn’t have enough memory for \(name).", false)
            case .tooLittleSpeech: ("SUMMARY_TOO_LITTLE_SPEECH", "There isn’t enough speech to summarise.", false)
            case .unsupportedLanguage(let code):
                (Self.language + code, "\(name) can’t summarise "
                    + (code.isEmpty ? "this language" : Locale.current.localizedString(forIdentifier: code) ?? code) + " on this \(device).", false)
            // The job waits for these.
            case .turnedOff, .notReady, .needsSetup, .ready: ("SUMMARY_NEEDS_SETUP", "\(name) isn’t set up.", true)
            }
        }
        return WorkFailure(code: code, message: message, technical: technical, model: model, remedy: canRetry ? .retry : .none)
    }

    init(_ kept: WorkFailure) {
        self = switch kept.code {
        case "SUMMARY_NO_TRANSCRIPT": .noTranscript
        case "SUMMARY_REFUSED": .refused
        case "SUMMARY_BUSY": .busy
        case "SUMMARY_TRANSCRIPT_CHANGED": .transcriptChanged
        case "SUMMARY_UNUSABLE": .unusable
        case "SUMMARY_NOT_LOADED": .notLoaded
        case "SUMMARY_NOT_ELIGIBLE": .unavailable(.deviceNotEligible)
        case "SUMMARY_TOO_LITTLE_MEMORY": .unavailable(.tooLittleMemory)
        case "SUMMARY_TOO_LITTLE_SPEECH": .unavailable(.tooLittleSpeech)
        case "SUMMARY_NEEDS_SETUP": .unavailable(.needsSetup)
        case let code where code.hasPrefix(Self.language): .unavailable(.unsupportedLanguage(String(code.dropFirst(Self.language.count))))
        // Also what the order itself says.
        default: .storage(kept.message ?? "")
        }
    }
}

public extension SummaryJobState {
    /// - Parameter runs: the kind of the job that has the device now.
    init(_ job: WorkJob, runs: WorkKind?) {
        self = switch job.state {
        // Which piece runs is only known to the service.
        case .preparing, .running: .preparing
        case .saving: .saving
        case .failed(let failure): .failed(SummaryFailure(failure))
        case .waiting(let wait):
            switch wait {
            case .recording: .waiting(.recording)
            case .tooHot: .waiting(.deviceTooHot)
            case .lowMemory: .waiting(.lowMemory)
            case .paused: .waiting(.paused)
            case .needs(let kind): .waiting(kind == .speakers ? .speakers : .transcript)
            case .needsModel: .waiting(.needsSetup)
            case .lowPower, .leftApp, .endedBySystem: .waiting(.appNotActive)
            case .checkingModel: .preparing
            case .turn: runs == nil ? .preparing : .waiting(.deviceBusy)
            }
        }
    }
}
