import Foundation

// The one order of everything that needs a model on the device: transcriptions, finding
// speakers and summaries. Screens still ask the service of each kind for new work; this is
// how they show the order and change it. Downloads are not part of it (`ModelSetupService`).

/// A job in the order. A transcription's is the id in its own job file.
public struct WorkJobID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
    public init() { rawValue = UUID() }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The values also break ties: of two jobs at one place, the lower one runs first.
public enum WorkKind: Int, Codable, CaseIterable, Sendable { case transcription, speakers, summary }

/// Who asked for a job.
public enum WorkOrigin: String, Codable, Sendable { case person, automatic }

/// What a waiting job waits for. When several apply, the first of this list is shown.
public enum WorkWait: Hashable, Sendable {
    /// A recording is running or being saved.
    case recording
    case tooHot
    case lowMemory
    /// Paused by hand. Only the person goes on with it.
    case paused
    /// Another job of the same recording comes first.
    case needs(WorkKind)
    /// The model's files are being checked. It ends by itself.
    case checkingModel
    /// `nil`: a model of the system.
    case needsModel(ModelID?)
    case lowPower
    /// It went on after the app was left, and the system or the person ended that. It goes on when the
    /// app is opened again.
    case endedBySystem
    case leftApp
    /// Its turn has not come.
    case turn
}

public enum WorkState: Hashable, Sendable {
    case waiting(WorkWait)
    /// The model is being loaded.
    case preparing
    /// `nil`: it cannot be measured.
    case running(fraction: Double?)
    case saving
    case failed(WorkFailure)
}

public struct WorkFailure: Hashable, Codable, Sendable {
    public enum Remedy: String, Codable, Sendable { case retry, setUpModel, none }

    /// Stable, never shown to people.
    public var code: String
    public var message: String?
    /// For whoever asks for the details.
    public var technical: String?
    public var model: ModelID?
    public var remedy: Remedy

    public init(code: String, message: String? = nil, technical: String? = nil, model: ModelID? = nil, remedy: Remedy) {
        self.code = code
        self.message = message
        self.technical = technical
        self.model = model
        self.remedy = remedy
    }
}

public struct WorkJob: Identifiable, Hashable, Sendable {
    public var id: WorkJobID
    public var recordingID: RecordingID
    public var kind: WorkKind
    public var origin: WorkOrigin
    public var state: WorkState
    /// The first that nothing holds back.
    public var isNext: Bool
    /// Asked to pause; it still finishes its piece.
    public var isPausing: Bool
    public var canPause: Bool
    public var canDoNext: Bool
    /// A pause drops what was done so far.
    public var pauseLosesProgress: Bool
    /// What is on disk, also while it waits. A cancel drops it.
    public var savedFraction: Double?
    /// The system has allowed it to go on after the app is left. Never before the system has said so.
    /// Low Power Mode stops it all the same: that stands in the snapshot.
    public var runsAfterLeaving: Bool

    public init(
        id: WorkJobID,
        recordingID: RecordingID,
        kind: WorkKind,
        origin: WorkOrigin = .person,
        state: WorkState,
        isNext: Bool = false,
        isPausing: Bool = false,
        canPause: Bool = false,
        canDoNext: Bool = false,
        pauseLosesProgress: Bool = false,
        savedFraction: Double? = nil,
        runsAfterLeaving: Bool = false
    ) {
        self.id = id
        self.recordingID = recordingID
        self.kind = kind
        self.origin = origin
        self.state = state
        self.isNext = isNext
        self.isPausing = isPausing
        self.canPause = canPause
        self.canDoNext = canDoNext
        self.pauseLosesProgress = pauseLosesProgress
        self.savedFraction = savedFraction
        self.runsAfterLeaving = runsAfterLeaving
    }
}

public struct WorkSnapshot: Hashable, Sendable {
    /// In the order they run, failed ones last.
    public var jobs: [WorkJob]
    public var isLowPower: Bool
    /// The person chose to go on in Low Power Mode. It counts until nothing is left or the app ends.
    public var allowsLowPower: Bool
    /// Saved work cannot be read now. Nothing runs and nothing was deleted; the next opening of
    /// the app reads it again. `jobs` may lack some.
    public var isUnreadable: Bool
    /// A damaged task was set aside, and nobody can say what it was. `setAsideWasSeen` ends it.
    public var hasSetAside: Bool
    /// The transcription model is loaded with no job, so that the first one does not wait for it.
    public var isPreparingModel = false

    public init(
        jobs: [WorkJob] = [], isLowPower: Bool = false, allowsLowPower: Bool = false, isUnreadable: Bool = false, hasSetAside: Bool = false
    ) {
        self.jobs = jobs
        self.isLowPower = isLowPower
        self.allowsLowPower = allowsLowPower
        self.isUnreadable = isUnreadable
        self.hasSetAside = hasSetAside
    }
}

/// A job that has just left the order, or failed. Not kept over a restart.
public struct WorkEnding: Hashable, Sendable {
    public enum Result: Hashable, Sendable { case done, failed(WorkFailure), cancelled }
    public var job: WorkJob
    public var result: Result

    public init(job: WorkJob, result: Result) {
        self.job = job
        self.result = result
    }
}

public enum WorkQueueError: Error, Hashable, Sendable {
    /// The change could not be written, so it was not made.
    case notSaved
    case notThere
}

public protocol WorkQueueService: Sendable {
    func snapshot() async -> WorkSnapshot
    /// A new stream for each caller. It starts with the current snapshot.
    func snapshots() async -> AsyncStream<WorkSnapshot>

    /// Puts a waiting job first. The running one finishes its piece and then stands second.
    func doNext(_ id: WorkJobID) async throws(WorkQueueError)
    /// Holds a job until `resume`, also over a restart.
    func pause(_ id: WorkJobID) async throws(WorkQueueError)
    func resume(_ id: WorkJobID) async throws(WorkQueueError)
    /// Drops what was done so far. An earlier transcript or summary stays.
    func cancel(_ id: WorkJobID) async throws(WorkQueueError)
    func retry(_ id: WorkJobID) async throws(WorkQueueError)
    /// Takes a failed job off the list. Nothing about the recording changes.
    func dismiss(_ id: WorkJobID) async throws(WorkQueueError)

    /// A new stream for each caller, from now on.
    func endings() async -> AsyncStream<WorkEnding>
    func continueInLowPower() async
    /// The person closed the message about `WorkSnapshot.hasSetAside`. It never comes back for the
    /// same task.
    func setAsideWasSeen() async
    /// The recording was deleted. Its jobs of every kind go without a failure.
    func recordingWasDeleted(_ id: RecordingID) async
}

public extension WorkQueueService {
    func setAsideWasSeen() async {}
    func recordingWasDeleted(_ id: RecordingID) async {}
}
