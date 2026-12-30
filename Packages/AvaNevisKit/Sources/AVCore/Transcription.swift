import Foundation

// Transcription as the rest of the app sees it. AVTranscription implements
// `TranscriptionService`.

/// Whether an engine can run on this device right now.
public enum EngineAvailability: Hashable, Sendable {
    case ready
    /// The model or language pack is not installed. Setup is an explicit step.
    case needsSetup
    /// The engine does not have this language.
    case unsupportedLanguage
    /// The device cannot run the engine. `reason` is shown to the user as it is.
    case unsupportedDevice(reason: String)
}

public struct EngineDescriptor: Hashable, Identifiable, Sendable {
    public var id: EngineID
    /// "Apple Speech", "Parakeet v3".
    public var name: String
    /// One plain sentence for Settings, naming where processing happens.
    public var summary: String
    /// BCP 47 codes the engine can transcribe. Empty means "detects by itself".
    public var languages: [String]
    /// The catalogue model the engine needs. `nil` for system models, and when it depends on
    /// the language: see `TranscriptionService.requiredModel(of:language:)`.
    public var requiredModel: ModelID?

    public init(id: EngineID, name: String, summary: String, languages: [String], requiredModel: ModelID?) {
        self.id = id
        self.name = name
        self.summary = summary
        self.languages = languages
        self.requiredModel = requiredModel
    }
}

/// Why a job is not running.
public enum TranscriptionWaitReason: Hashable, Sendable {
    /// Behind another job. One heavy model runs at a time.
    case queued
    /// The app left the screen. The job continues when the user returns.
    case appNotActive
    /// The engine's model is not set up.
    case needsModelSetup
    /// Another heavy job (a summary, for example) holds the device.
    case deviceBusy
}

/// The live state of a recording's transcription job. Not stored in the
/// library; the stored state is `Recording.transcription`.
public enum TranscriptionJobState: Hashable, Sendable {
    case waiting(TranscriptionWaitReason)
    /// The model is loading. First load after an install can take over a minute.
    case preparing
    /// `fraction` is 0...1 of the audio already transcribed and checkpointed.
    case running(fraction: Double)
    case completed
    case failed(code: String, message: String?)
}

public struct TranscriptionJobUpdate: Hashable, Sendable {
    public var recordingID: RecordingID
    public var engine: EngineID
    public var state: TranscriptionJobState

    public init(recordingID: RecordingID, engine: EngineID, state: TranscriptionJobState) {
        self.recordingID = recordingID
        self.engine = engine
        self.state = state
    }
}

public enum TranscriptionError: Error, Hashable, Sendable {
    case engineUnavailable(EngineID, EngineAvailability)
    case audioOnlyRecording
    case audioUnreadable(String)
    case modelLoadFailed(String)
    case engineFailed(String)
    case cancelled
    /// The recording's transcript carries hand-made things that a new transcript
    /// cannot keep, and the request has no answer for it as it is now. Nothing was
    /// queued or changed. Ask the user, then enqueue with `request.replacement`.
    case replacementNeedsAnswer(TranscriptHandwork)
}

/// What the app knows about a recording's request before the library does: a language chosen
/// while the recording was being saved, or an engine for one that had none.
public protocol OutstandingRequests: Sendable {
    /// `nil`: what is saved with the recording counts.
    func request(for recording: Recording) async -> TranscriptionRequest?
    /// The recording has it now, or something that was chosen after it.
    func took(_ request: TranscriptionRequest, for id: RecordingID) async
}

public protocol TranscriptionService: Sendable {
    func engines() async -> [EngineDescriptor]
    func availability(of engine: EngineID, language: String?) async -> EngineAvailability

    /// The catalogue model that `engine` needs for `language`. `nil` for a system model, and
    /// for a language the engine does not have.
    func requiredModel(of engine: EngineID, language: String?) async -> ModelID?

    /// Queues a recording. The job is saved to disk at once, runs in short
    /// windows with a checkpoint after each, and survives a relaunch. It never
    /// runs with another engine than the one asked for.
    ///
    /// Throws `replacementNeedsAnswer` when a transcript with hand-made things
    /// would be replaced and `request.replacement` does not answer for it. No job,
    /// queued or resumed, ever replaces such a transcript without that answer.
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError)

    /// For everything that hands a saved recording over by itself. Queues what the recording
    /// asks for now, and leaves a job that is there, or a recording that is done, alone.
    /// - Parameter request: what the caller believes. The recording's own counts when it differs.
    /// - Returns: what was asked for in the end. Nothing was queued for `nil` and
    ///   `EngineID.unassigned`.
    func enqueuePending(_ id: RecordingID, request: TranscriptionRequest?) async throws(TranscriptionError) -> TranscriptionRequest?

    /// Asks something else for a recording whose transcription has not started, also after a
    /// relaunch and while it waits for a download. `false`: it has started or is done, and
    /// nothing was changed. A request for `EngineID.unassigned` is kept and never run.
    func change(_ id: RecordingID, to request: TranscriptionRequest) async throws(TranscriptionError) -> Bool

    func cancel(_ id: RecordingID) async

    /// Drops the job of a recording that the library no longer lists. Nothing is
    /// written about it, and the job of a listed recording goes on: a restore can
    /// have come first. To be called after a delete.
    func dropJobIfDeleted(_ id: RecordingID) async

    /// Queues every `pending` recording that has a stored request. Called at launch.
    func resumePending() async

    /// The app tells the service when it is on screen. Off screen on iPhone the
    /// running job stops after its current window and waits.
    func setAppActive(_ active: Bool) async

    func jobState(for id: RecordingID) async -> TranscriptionJobState?

    /// The error behind a failed job, for whoever asks for the details. `nil` after a
    /// restart, and when there is none.
    func failureDetail(for id: RecordingID) async -> String?

    /// The state of every job the service knows, read in one step. A recording
    /// without a job is not in it. For a list: one call, not one per row.
    func jobStates() async -> [RecordingID: TranscriptionJobState]

    /// A new stream for each caller.
    func jobUpdates() async -> AsyncStream<TranscriptionJobUpdate>
}

public extension TranscriptionService {
    /// For doubles without a queue of their own, as the next one.
    func enqueuePending(_ id: RecordingID, request: TranscriptionRequest?) async throws(TranscriptionError) -> TranscriptionRequest? {
        if let request, request.engine != .unassigned { try await enqueue(id, request: request) }
        return request
    }

    /// For doubles without a queue of their own.
    func change(_ id: RecordingID, to request: TranscriptionRequest) async throws(TranscriptionError) -> Bool {
        try await enqueue(id, request: request)
        return true
    }

    func failureDetail(for id: RecordingID) async -> String? { nil }

    func requiredModel(of engine: EngineID, language: String?) async -> ModelID? {
        await engines().first { $0.id == engine }?.requiredModel
    }
}

// MARK: - One heavy model at a time

/// The one gate every heavy model job goes through: transcription today,
/// summaries later. One holder at a time, first come first served.
public actor HeavyWorkGate {
    public struct Lease: Hashable, Sendable {
        public let id: UUID
        public let owner: String
    }

    private var current: Lease?
    private var waiters: [(id: UUID, owner: String, continuation: CheckedContinuation<Lease?, Never>)] = []

    public init() {}

    /// The owner of the current lease, for "the device is busy with …".
    public var holder: String? { current?.owner }

    /// Whether somebody waits for a turn.
    public var isAwaited: Bool { !waiters.isEmpty }

    /// How many tasks are waiting for their turn.
    var waiterCount: Int { waiters.count }

    /// Waits for the gate. Throws `CancellationError` when the task is
    /// cancelled while waiting; the place in the queue is given up.
    public func acquire(owner: String) async throws -> Lease {
        try Task.checkCancellation()
        if current == nil {
            let lease = Lease(id: UUID(), owner: owner)
            current = lease
            return lease
        }
        let waiterID = UUID()
        let lease = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Lease?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiters.append((waiterID, owner, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        guard let lease else { throw CancellationError() }
        // The gate can be handed over between the cancellation and the moment the
        // waiter is taken out of the queue. A cancelled caller must not hold it.
        if Task.isCancelled {
            release(lease)
            throw CancellationError()
        }
        return lease
    }

    /// Takes the gate only if it is free.
    public func tryAcquire(owner: String) -> Lease? {
        guard current == nil else { return nil }
        let lease = Lease(id: UUID(), owner: owner)
        current = lease
        return lease
    }

    /// Gives the gate back. Releasing a lease that is not the current one does nothing.
    public func release(_ lease: Lease) {
        guard current == lease else { return }
        current = nil
        guard !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        let granted = Lease(id: UUID(), owner: next.owner)
        current = granted
        next.continuation.resume(returning: granted)
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: nil)
    }
}
