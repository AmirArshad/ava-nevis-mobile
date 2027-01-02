import Foundation

// Between the one order of all model work (AVWork) and the services that do it: AVTranscription,
// AVSpeakers and AVSummaries. The order decides who runs and holds the gate; a service only works.

/// What is asked for, as it is kept with the job. Each kind uses its own fields. A transcription
/// uses none: its own job file says it.
public struct WorkRequest: Hashable, Codable, Sendable {
    /// Of a summary: `SummaryWriter.stored`.
    public var writer: String?
    /// The work has begun anew once, because the transcript changed.
    public var once: Bool?
    /// Of a summary. `nil`: it follows the tag until the work begins.
    public var format: String?
    /// The summary that the person agreed to replace.
    public var replaces: String?
    /// How many speakers there are, if the person said so.
    public var speakers: Int?
    /// The answer about names that new speakers would replace.
    public var replacement: ReplacementAnswer?
    /// Of speakers: `SpeakerRequest.isAfterSetup`.
    public var afterSetup: Bool?
    /// Of speakers: `SpeakerRequest.setupOf`. Not in every file with `afterSetup`.
    public var setupOf: ModelID?

    public init(
        writer: String? = nil, once: Bool? = nil, format: String? = nil, replaces: String? = nil,
        speakers: Int? = nil, replacement: ReplacementAnswer? = nil, afterSetup: Bool? = nil, setupOf: ModelID? = nil
    ) {
        self.writer = writer
        self.once = once
        self.format = format
        self.replaces = replaces
        self.speakers = speakers
        self.replacement = replacement
        self.afterSetup = afterSetup
        self.setupOf = setupOf
    }
}

/// A job as its service gets it.
public struct WorkTicket: Hashable, Sendable {
    public var id: WorkJobID
    public var recordingID: RecordingID
    public var kind: WorkKind
    public var origin: WorkOrigin
    public var request: WorkRequest

    public init(id: WorkJobID, recordingID: RecordingID, kind: WorkKind, origin: WorkOrigin, request: WorkRequest = WorkRequest()) {
        self.id = id
        self.recordingID = recordingID
        self.kind = kind
        self.origin = origin
        self.request = request
    }
}

/// What would begin by itself after a transcription.
public enum WorkFollowing: Hashable, Sendable {
    case nothing, unknown
    case engine(WorkEngine)
}

/// An unfinished transcription, as its own job file says.
public struct SavedTranscription: Hashable, Sendable {
    public var id: WorkJobID
    public var recordingID: RecordingID
    public var origin: WorkOrigin
    /// Its place among those that the order has no file of.
    public var sequence: Int
    public var savedFraction: Double?
    /// It failed, and its finished transcript is kept, because only saving it did not work. It does not
    /// run. The order lists it, so that nobody has a text left that they cannot see.
    public var failure: WorkFailure?

    public init(
        id: WorkJobID, recordingID: RecordingID, origin: WorkOrigin = .person, sequence: Int, savedFraction: Double? = nil, failure: WorkFailure? = nil
    ) {
        self.id = id
        self.recordingID = recordingID
        self.origin = origin
        self.sequence = sequence
        self.savedFraction = savedFraction
        self.failure = failure
    }
}

/// Whether a job could run, apart from its turn.
public enum WorkReadiness: Hashable, Sendable {
    case ready
    /// Its model's files are being checked.
    case checking
    /// `nil`: a model of the system.
    case missing(ModelID?)
    /// Its result is in the library already. It never runs again and holds nobody up.
    case saved
    /// It was begun unasked and is not wanted any more. It goes without a word.
    case notWanted
}

public enum WorkInterruption: Hashable, Sendable { case recording, tooHot, leftApp, paused }

/// How a turn ended.
public struct WorkTurn: Hashable, Sendable {
    public enum End: Hashable, Sendable {
        /// The result is in the library.
        case done
        /// `HeavyWorkGate.mayGoOn` said no, or it was interrupted. `losesProgress`: something was
        /// done that is not on disk, and it begins anew.
        case gaveWay(losesProgress: Bool)
        case notReady(WorkReadiness)
        case failed(WorkFailure)
    }

    public enum Model: Hashable, Sendable {
        case closed
        /// Kept for the next job of this kind. `letGo` closes it.
        case loaded
        /// A call does not come back, and the model may be in memory with it. The gate stays taken
        /// until `WorkDesk.stuckCallEnded`.
        case stuck
    }

    public var end: End
    public var model: Model

    public init(_ end: End, model: Model = .closed) {
        self.end = end
        self.model = model
    }
}

/// The service of one kind of work, as the order sees it. It never takes or releases the gate.
public protocol WorkPerformer: Sendable {
    /// Asked for each new job, and again after `WorkDesk.readinessChanged`. May take its time.
    func readiness(of job: WorkTicket) async -> WorkReadiness

    /// What would do the work now. Asked together with `readiness`. `nil`: nothing that may work
    /// after the app is left.
    func engine(of job: WorkTicket) async -> WorkEngine?

    /// Works on a job from its last saved piece, until it ends or has to give way. The order asks
    /// for one job at a time and holds the gate for it. After every `await` that comes before a
    /// call into a model, and after each piece, the service asks `HeavyWorkGate.mayGoOn(lease)`.
    /// Speakers and summaries fail here when the recording has no transcript in the end.
    func perform(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn

    /// Stops the running step of the job at once; `perform` then comes back. Only called where the
    /// piece must not be finished. When the app is left, a service may let a model finish that
    /// can work off screen. Must not wait for the step.
    func interrupt(_ id: WorkJobID, for reason: WorkInterruption) async

    /// Closes a model that was kept `loaded`. `false`: it does not leave, as with `stuck`, and
    /// `lease` is the one that `WorkDesk.stuckCallEnded` gets.
    func letGo(_ lease: HeavyWorkGate.Lease) async -> Bool

    /// Ends the job for good and drops what it has done so far. Its order file is gone already,
    /// except for a transcription: that is over once its own file says so, and `false` means that
    /// it is too late or could not be written. Also asked when a failed transcription is dismissed.
    func discard(_ job: WorkTicket) async -> Bool

    /// Whether a recording whose transcript has just been saved gets a job of this kind unasked:
    /// the setting is on, and the model is there, being checked or not known yet.
    func isWantedUnasked(for id: RecordingID) async -> Bool

    /// Of speakers only: what would follow a transcription that ends now. Asked again after
    /// `WorkDesk.readinessChanged`.
    func followsUnasked() async -> WorkFollowing

    /// Of transcription only: the jobs in its own files. `nil`: they cannot be read now.
    func savedJobs() async -> [SavedTranscription]?

    /// Of transcription only: whether a model is there that the system has not prepared for this device
    /// yet. That takes up to a minute or more, once, and the first job would wait for it.
    func hasModelToPrepare() async -> Bool

    /// Of transcription only: loads that model with no job, as part of a turn. Done once, whatever
    /// becomes of it. A job that comes meanwhile goes on with the model.
    func prepareModel(_ lease: HeavyWorkGate.Lease) async -> WorkTurn

    /// Of transcription only: asks for a failed job again. The new job comes back through
    /// `WorkDesk.transcriptionJoined`. `false`: nothing was queued.
    func askAgain(_ job: WorkTicket) async -> Bool
}

public extension WorkPerformer {
    func engine(of job: WorkTicket) async -> WorkEngine? { nil }
    func letGo(_ lease: HeavyWorkGate.Lease) async -> Bool { true }
    func isWantedUnasked(for id: RecordingID) async -> Bool { false }
    func followsUnasked() async -> WorkFollowing { .nothing }
    func savedJobs() async -> [SavedTranscription]? { [] }
    func hasModelToPrepare() async -> Bool { false }
    func prepareModel(_ lease: HeavyWorkGate.Lease) async -> WorkTurn { WorkTurn(.done) }
    func askAgain(_ job: WorkTicket) async -> Bool { false }
}

/// What a service tells the order. No call waits for a service, except `start`, and
/// `isWantedUnasked`, which must not wait for a transcription.
public protocol WorkDesk: WorkQueueService, AnyObject {
    /// Reads everything that is saved, once. `false`: something could not be read, and until it can
    /// be nothing may be recovered, made or removed. The one call that waits for a service: it asks
    /// transcription for its `savedJobs`.
    @discardableResult
    func start() async -> Bool

    /// Speakers or a summary was asked for. The job is on disk when this returns. Nothing changes
    /// when the recording has one already. When it cannot be written it is shown as failed.
    @discardableResult
    func add(_ kind: WorkKind, for id: RecordingID, _ request: WorkRequest, origin: WorkOrigin) async -> WorkJobID
    /// The unfinished or failed job of a recording.
    func job(_ kind: WorkKind, for id: RecordingID) async -> WorkJobID?
    func request(of id: WorkJobID) async -> WorkRequest?
    /// What was settled when the work began.
    func setRequest(_ request: WorkRequest, of id: WorkJobID) async throws(WorkQueueError)

    /// A model was set up, checked or removed, or a setting changed.
    func readinessChanged(_ kind: WorkKind) async

    /// Before a model loads, with no other one in memory. Counts the start of speakers and a summary.
    /// `false`: nothing may load, and the turn ends. The app ended too often at it and the job has
    /// failed, or memory ran short in this turn and the device rests first. A transcription counts in
    /// its own file. `engine`: the one that loads, whatever was said before.
    func willLoad(_ id: WorkJobID, with engine: WorkEngine?) async -> Bool
    /// The engine of the running job failed in a way that the system can have caused. Not to be asked
    /// about damaged files or an answer without sense. `true`: the app was not on screen at some moment
    /// since the last piece, and there the system can take away the chip that the engine works on. Then that says nothing about the job: the turn
    /// ends without a failure, and the job goes on when the app is opened again. It does not work off
    /// screen any more before a piece of it was saved on screen.
    func isFailureOfLeaving(_ id: WorkJobID) async -> Bool
    func isRunning(_ id: WorkJobID, fraction: Double?) async
    /// Of a summary: what is finished of it, as `savePieces` got it. `nil`: nothing, or it cannot be read.
    func pieces(of id: WorkJobID) async -> Data?
    /// Durably, beside the job's own file, in place of what was there. It goes with the job.
    /// `false`: the disk is full, or the job is over. As JSON with how much is done as `fraction`,
    /// which is all that the order reads of it, after a restart.
    func savePieces(_ pieces: Data, of id: WorkJobID) async -> Bool
    /// A piece is on disk. Before the service asks whether it may go on.
    func savedPiece(of id: WorkJobID, fraction: Double?) async
    /// The same for a piece that could not be saved and is only in memory. An end of the app loses
    /// it, so the starts are still counted.
    func finishedPiece(of id: WorkJobID, fraction: Double?) async
    /// Before the result is saved. `false`: the job was cancelled, and nothing may be saved.
    func willSave(_ id: WorkJobID) async -> Bool
    /// The call behind `WorkTurn.Model.stuck` came back, and its model is closed.
    func stuckCallEnded(_ lease: HeavyWorkGate.Lease) async

    /// Its own job files cannot be read any more, or can be again. In between nothing runs, of any
    /// kind. Not needed at launch, where `savedJobs` says it.
    func transcriptionsCanBeRead(_ canBeRead: Bool) async
    /// After its own job file was written.
    func transcriptionJoined(_ job: SavedTranscription) async
    /// The person has just done something for this transcription: asked for it, stopped its recording,
    /// imported its file or changed its language. Not when the app finds it again by itself.
    func wasAskedFor(_ id: WorkJobID) async
    /// Between saving a transcript and removing the job file. `false`: the speakers' job could not
    /// be written; the transcription keeps its files, answers `saved` and asks again later.
    func transcriptWasSaved(for id: RecordingID) async -> Bool
    /// Its job file is gone, or, for a failure, just before the library is told. `nil`: the
    /// recording was deleted, or the job was replaced.
    func transcriptionEnded(_ id: WorkJobID, _ result: WorkEnding.Result?) async
}

public extension WorkDesk {
    func isFailureOfLeaving(_ id: WorkJobID) async -> Bool { false }
    func wasAskedFor(_ id: WorkJobID) async {}
}
