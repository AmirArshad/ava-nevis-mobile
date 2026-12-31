import AVCore
import Foundation

/// Stable codes stored with a failed transcription.
public enum TranscriptionFailureCode {
    public static let cancelled = "CANCELLED"
    public static let audioUnreadable = "AUDIO_UNREADABLE"
    public static let modelLoadFailed = "MODEL_LOAD_FAILED"
    public static let engineFailed = "ENGINE_FAILED"
    public static let engineMissing = "ENGINE_NOT_AVAILABLE"
    public static let languageUnsupported = "ENGINE_LANGUAGE_UNSUPPORTED"
    public static let deviceUnsupported = "ENGINE_DEVICE_UNSUPPORTED"
    public static let timeLimit = "TRANSCRIPTION_TIME_LIMIT"
    public static let repeatedlyInterrupted = "TRANSCRIPTION_REPEATEDLY_INTERRUPTED"
    public static let checkpointFailed = "CHECKPOINT_WRITE_FAILED"
    public static let saveFailed = "TRANSCRIPT_SAVE_FAILED"
    /// The transcript that would be replaced has hand-made things, and there is no answer
    /// about it as it is now. It stays as it is.
    public static let replacementNotConfirmed = "REPLACEMENT_NOT_CONFIRMED"
}

/// Transcriptions, each a job on disk, and the one that works on them when the order of all model
/// work (`WorkDesk`) says so.
///
/// A job runs in windows of about 30 seconds, with a durable checkpoint after each. It runs only
/// with the engine it was asked for: when that engine cannot run, the job waits or fails, and
/// never moves to another one. A finished transcript is saved without a turn of its own.
///
/// A call into an engine that does not come back cannot be stopped, and its model may stay in
/// memory with it. Its job fails, and the order lets nothing else load until the call ends.
public actor TranscriptionQueue: TranscriptionService, WorkPerformer {
    struct Registration: Sendable {
        var id: EngineID
        /// Called again when an engine hung and its instance had to be given up.
        var make: @Sendable () -> any TranscriptionEngine
    }

    struct Tuning: Sendable {
        /// Tries for one window. Any error the engine reports for a window counts
        /// as possibly passing, except a missing model and the time limit.
        var windowAttempts = 3
        var loadLimitSeconds = 15 * 60
        var unloadLimitSeconds = 60
    }

    /// A job the app died on this many times at the same window, without a clean
    /// pause, is given up. Without this, an engine that crashes the app on one
    /// window would crash it at every launch.
    static let maximumStarts = 5

    private struct LoadedEngine {
        var engine: any TranscriptionEngine
        var key: String
        var compute: EngineCompute
    }

    private let library: any RecordingLibrary
    private let decoder: any AudioFileDecoding
    private let gate: HeavyWorkGate
    private let store: JobStore
    private let environment: RunEnvironment
    private let registrations: [Registration]
    private let outstanding: (any OutstandingRequests)?
    private let tuning: Tuning
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private let updates = Broadcaster<TranscriptionJobUpdate>()

    private var engineInstances: [EngineID: any TranscriptionEngine] = [:]
    private var jobs: [JobRecord] = []
    /// The last update sent for each recording.
    private var states: [RecordingID: TranscriptionJobUpdate] = [:]
    /// The errors behind failed jobs, for the details on screen. Only of this launch: the
    /// library keeps the code and the sentence.
    private var technical: [RecordingID: String] = [:]
    /// Jobs that ended as failed while the library could not be told. The library
    /// still calls them pending, and they must not run again because of that.
    private var untold: [RecordingID: JobRecord] = [:]
    /// Failed jobs whose transcript is finished and could not be saved. It stays in their folder, so
    /// that trying again only saves it. It goes when the failure is dismissed, when something else
    /// is asked for, and with the recording.
    private var unsaved: [RecordingID: JobRecord] = [:]
    private var secondsSpent: [UUID: Int] = [:]
    private var startCounted: Set<UUID> = []
    /// Of the jobs that were read from disk.
    private var savedFractions: [UUID: Double] = [:]
    private var restored = false
    /// A saved job could not be read. Until all of them can be read again, no job is made,
    /// started or removed because of what the folder seems to hold.
    private(set) var hasNoAccess = false
    private var tellingAccess: Task<Void, Never>?
    /// `resumePending` was asked for while the order could not be read.
    private var owesRecovery = false
    /// A transcript is saved, and the speakers' job for it could not be written.
    private var owesSpeakers = false
    private var lastSequence = 0
    /// Choices of the person are counted when they are made, and an answer of an engine can hold
    /// one up. The latest that was taken for a recording.
    private var lastTurn = 0
    private var takenTurns: [RecordingID: Int] = [:]

    /// The order of all model work. It holds this service, and not the other way round.
    private weak var desk: (any WorkDesk)?
    private var following: Task<Void, Never>?
    private var runningJob: UUID?
    private var currentCall: BoundedCall?
    private var loaded: LoadedEngine?
    /// Of the turn that goes on, or of the model that is kept.
    private var lease: HeavyWorkGate.Lease?
    /// In this turn a call into an engine did not come back.
    private var isStuck = false
    private var setupObservers: [String: Task<Void, Never>] = [:]
    /// `nil`: nothing is prepared ahead.
    private let prepared: PreparedModel?
    private var preparing: Task<Void, Never>?

    private var ledgerBusy = false
    private var ledgerWaiters: [CheckedContinuation<Void, Never>] = []

    /// The queue with the engines of the app.
    ///
    /// - Parameters:
    ///   - parakeetEncoder: The encoder of the variant that `modelSetup` pins. With
    ///     another one, Parakeet jobs wait for setup and nothing is loaded.
    ///   - outstanding: Asked before a job is made or read from disk.
    public init(
        library: any RecordingLibrary,
        decoder: any AudioFileDecoding,
        modelSetup: any ModelSetupService,
        speechAssets: AppleSpeechAssets,
        gate: HeavyWorkGate,
        directories: AppDirectories,
        environment: RunEnvironment = .current(),
        parakeetEncoder: ParakeetEncoder = .corrected,
        outstanding: (any OutstandingRequests)? = nil
    ) {
        self.init(
            library: library,
            decoder: decoder,
            gate: gate,
            directories: directories,
            environment: environment,
            registrations: [
                Registration(id: .appleSpeech) { AppleSpeechEngine(assets: speechAssets, environment: environment) },
                Registration(id: .parakeetV3) { ParakeetEngine(setup: modelSetup, encoder: parakeetEncoder) },
                Registration(id: .tinyASR) { TinyASREngine(setup: modelSetup) },
            ],
            outstanding: outstanding,
            prepared: PreparedModel()
        )
    }

    init(
        library: any RecordingLibrary,
        decoder: any AudioFileDecoding,
        gate: HeavyWorkGate,
        directories: AppDirectories,
        environment: RunEnvironment,
        registrations: [Registration],
        tuning: Tuning = Tuning(),
        outstanding: (any OutstandingRequests)? = nil,
        prepared: PreparedModel? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.library = library
        self.decoder = decoder
        self.gate = gate
        self.environment = environment
        self.registrations = registrations
        self.outstanding = outstanding
        self.tuning = tuning
        self.prepared = prepared
        self.sleep = sleep
        self.now = now
        store = JobStore(root: directories.transcriptionJobs)
    }

    deinit {
        for observer in setupObservers.values { observer.cancel() }
        following?.cancel()
        preparing?.cancel()
        updates.finish()
    }

    /// Before the order starts. Without one no job runs.
    public func follow(_ desk: any WorkDesk) async {
        self.desk = desk
        let snapshots = await desk.snapshots()
        following?.cancel()
        following = Task { [weak self] in for await snapshot in snapshots { await self?.show(snapshot) } }
        guard prepared != nil, let engine = engine(.parakeetV3) else { return }
        // Also when it has just been downloaded.
        preparing?.cancel()
        preparing = Task { [weak self] in for await _ in await engine.readySignals(language: nil) { await self?.readinessChanged() } }
    }

    // MARK: - TranscriptionService

    public func engines() async -> [EngineDescriptor] {
        var result: [EngineDescriptor] = []
        for registration in registrations {
            if let engine = engine(registration.id) { result.append(await engine.descriptor()) }
        }
        return result
    }

    public func availability(of engine: EngineID, language: String?) async -> EngineAvailability {
        guard let engine = self.engine(engine) else {
            return .unsupportedDevice(reason: "This version of AvaNevis does not have this engine.")
        }
        return await engine.availability(language: language)
    }

    public func requiredModel(of engine: EngineID, language: String?) async -> ModelID? {
        await self.engine(engine)?.requiredModel(language: language)
    }

    /// Asking again for what is already queued changes nothing. Asking with
    /// another engine or language replaces the job. When only the answer about the old
    /// transcript is another one, the job takes it and keeps what it has done.
    public func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {
        let turn = nextTurn()
        let older = try await undelivered(for: id)
        // Refuse what can never run before anything is changed.
        let availability = await availability(of: request.engine, language: request.language)
        switch availability {
        case .ready, .needsSetup: break
        case .unsupportedLanguage, .unsupportedDevice: throw .engineUnavailable(request.engine, availability)
        }

        try await requireOrder()
        await lockLedger()
        defer { unlockLedger() }
        // A later choice is in place, and this one is over.
        guard turn > takenTurns[id, default: 0] else { return }
        try await requireJobs()

        let recording = try await listed(id)
        guard !recording.audioOnly else { throw .audioOnlyRecording }
        try await checkAnswer(request, for: id)

        var existing = jobs.first { $0.recordingID == id }
        // Its transcript is in the library already and only the job file was left: that job
        // is over, and this is a new request.
        if let done = existing, let result = try readable({ () throws(NoAccess) in try store.result(for: done.id) }), Self.isSaved(result, in: recording) {
            await forget(done, .done)
            existing = nil
        }
        defer { takenTurns[id] = turn }
        if let existing, existing.request == request {
            await wasAskedFor(existing)
            await readinessChanged()
        } else if let existing, existing.request.engine == request.engine, existing.request.language == request.language {
            try await take(request.replacement, for: existing)
            await wasAskedFor(existing)
            await readinessChanged()
        } else {
            try await replace(existing, of: id, with: request, .person)
        }
        if let older { await outstanding?.took(older, for: id) }
    }

    /// A new job for a recording, in place of `existing`. Needs the ledger lock.
    private func replace(_ existing: JobRecord?, of id: RecordingID, with request: TranscriptionRequest, _ origin: WorkOrigin) async throws(TranscriptionError) {
        let record = JobRecord(id: UUID(), recordingID: id, request: request, sequence: nextSequence())
        let finished = unsaved[id].flatMap { $0.request.engine == request.engine && $0.request.language == request.language ? $0.id : nil }
        do { try store.create(record, withResultOf: finished) } catch {
            store.remove(record.id)
            throw .engineFailed("Transcription could not be started. Check your free storage.")
        }
        do { try await library.markTranscriptionPending(id, request: request) } catch {
            store.remove(record.id)
            throw .engineFailed("The library could not be updated.")
        }
        // What the person asked for stays theirs when the app puts another request in its place.
        var asked = origin
        if let existing, origin == .automatic,
           await desk?.snapshot().jobs.first(where: { $0.id.rawValue == existing.id })?.origin == .person { asked = .person }
        if let existing { await forget(existing) }
        removeEnded(id)
        jobs.append(record)
        await join(record, asked)
        if origin == .person { await wasAskedFor(record) }
        // It needs the ledger lock too, so it comes after this.
        if finished != nil { Task { await finishSaved() } }
    }

    /// What is left on disk of a job that failed. Needs the ledger lock.
    private func removeEnded(_ id: RecordingID) {
        for old in [untold.removeValue(forKey: id), unsaved.removeValue(forKey: id)] { if let old { store.remove(old.id) } }
    }

    /// The order gets it when its own file is on disk.
    private func join(_ record: JobRecord, _ origin: WorkOrigin) async {
        setState(.waiting(.queued), for: record)
        await desk?.transcriptionJoined(saved(record, origin))
    }

    /// - Parameter origin: Not in the job file: the order has it in its own. One without that counts as asked for.
    private func saved(_ job: JobRecord, _ origin: WorkOrigin = .person) -> SavedTranscription {
        SavedTranscription(
            id: WorkJobID(rawValue: job.id), recordingID: job.recordingID, origin: origin, sequence: job.sequence, savedFraction: savedFractions[job.id]
        )
    }

    private func wasAskedFor(_ job: JobRecord) async { await desk?.wasAskedFor(WorkJobID(rawValue: job.id)) }

    private func readinessChanged() async { await desk?.readinessChanged(.transcription) }

    public func enqueuePending(_ id: RecordingID, request: TranscriptionRequest?, origin: WorkOrigin) async throws(TranscriptionError) -> TranscriptionRequest? {
        var request = request
        while true {
            let availability: EngineAvailability = if let request, request.engine != .unassigned {
                await availability(of: request.engine, language: request.language)
            } else { .ready }
            let now = try await handOver(id, believing: request, availability, origin)
            if now.isSettled { return now.request }
            // It asks for something else by now, and that has to be looked at first.
            request = now.request
        }
    }

    /// One look under the ledger lock. Not settled: the recording asks for another request than
    /// the one whose `availability` is known, and nothing was done.
    private func handOver(
        _ id: RecordingID, believing request: TranscriptionRequest?, _ availability: EngineAvailability, _ origin: WorkOrigin
    ) async throws(TranscriptionError) -> (request: TranscriptionRequest?, isSettled: Bool) {
        try await requireOrder()
        await lockLedger()
        defer { unlockLedger() }
        try await requireJobs()
        let recording = try await listed(id)
        guard !recording.audioOnly else { throw .audioOnlyRecording }
        if let existing = jobs.first(where: { $0.recordingID == id }) {
            if try !hasStarted(existing), let wanted = await outstandingRequest(for: recording), try await put(wanted, on: recording, origin) {
                await outstanding?.took(wanted, for: id)
                return (wanted, true)
            }
            if origin == .person { await wasAskedFor(existing) }
            await readinessChanged()
            return (existing.request, true)
        }
        // Done, or failed for a reason that only the person can answer.
        guard recording.transcription == .pending, untold[id] == nil else { return (recording.transcriptionRequest ?? request, true) }
        let late = await outstandingRequest(for: recording)
        guard let wanted = late ?? recording.transcriptionRequest ?? request else { return (nil, true) }
        guard wanted == request else { return (wanted, false) }
        switch availability {
        case .ready, .needsSetup: break
        case .unsupportedLanguage, .unsupportedDevice: throw .engineUnavailable(wanted.engine, availability)
        }
        try await checkAnswer(wanted, for: id)
        _ = try await put(wanted, on: recording, origin)
        if late != nil { await outstanding?.took(wanted, for: id) }
        return (wanted, true)
    }

    /// What was chosen for a recording and is not in the library yet. Asked before a job of a
    /// recording is made or read from disk, so that none starts with what was chosen before.
    /// Needs the ledger lock.
    private func outstandingRequest(for recording: Recording) async -> TranscriptionRequest? {
        guard recording.transcription == .pending, var wanted = await outstanding?.request(for: recording) else { return nil }
        wanted.replacement = recording.transcriptionRequest?.replacement
        return wanted
    }

    private func listed(_ id: RecordingID) async throws(TranscriptionError) -> Recording {
        guard let recording = try await stored(id) else { throw .audioUnreadable("The recording is not in the library.") }
        return recording
    }

    private func stored(_ id: RecordingID) async throws(TranscriptionError) -> Recording? {
        do { return try await library.recording(id) } catch { throw .audioUnreadable("The library could not be read.") }
    }

    private func checkAnswer(_ request: TranscriptionRequest, for id: RecordingID) async throws(TranscriptionError) {
        let handwork: TranscriptHandwork?
        do { handwork = try await library.transcriptHandwork(for: id) } catch { throw .audioUnreadable("The saved transcript could not be read.") }
        if let handwork, !Self.isAnswered(request, for: handwork) { throw .replacementNeedsAnswer(handwork) }
    }

    public func change(_ id: RecordingID, to request: TranscriptionRequest) async throws(TranscriptionError) -> Bool {
        let turn = nextTurn()
        var request = request
        let older = try await undelivered(for: id)
        if request.engine != .unassigned {
            switch await availability(of: request.engine, language: request.language) {
            case .ready, .needsSetup: break
            // Kept with the recording all the same, and never run.
            case .unsupportedLanguage, .unsupportedDevice: request.engine = .unassigned
            }
        }

        try await requireOrder()
        await lockLedger()
        defer { unlockLedger() }
        guard !Task.isCancelled else { throw .cancelled }
        // A later choice is in place, and this one is over.
        guard turn > takenTurns[id, default: 0] else { return true }
        try await requireJobs()
        guard try await put(request, on: try await listed(id), .person) else { return false }
        takenTurns[id] = turn
        if let older { await outstanding?.took(older, for: id) }
        return true
    }

    /// What was chosen for a recording before now and is not delivered yet. It is over once a
    /// newer choice is taken, or a later hand-over would bring it back.
    private func undelivered(for id: RecordingID) async throws(TranscriptionError) -> TranscriptionRequest? {
        guard let outstanding, let recording = try await stored(id) else { return nil }
        return await outstanding.request(for: recording)
    }

    private func nextTurn() -> Int {
        lastTurn += 1
        return lastTurn
    }

    /// Gives a recording that has not started another request. `false`: it has, or it is done.
    /// Needs the ledger lock.
    private func put(_ request: TranscriptionRequest, on recording: Recording, _ origin: WorkOrigin) async throws(TranscriptionError) -> Bool {
        let id = recording.id
        var request = request
        if recording.audioOnly {
            do { try await library.keepTranscriptionRequest(request, for: id) } catch { throw .engineFailed("The library could not be updated.") }
            return true
        }
        guard recording.transcription == .pending else { return false }
        let existing = jobs.first { $0.recordingID == id }
        if let existing, try hasStarted(existing) {
            // With just this, when the same choice came another way first.
            return existing.request.engine == request.engine && existing.request.language == request.language
        }
        // The answer about an old transcript goes with the recording, whatever the language.
        request.replacement = (existing?.request ?? recording.transcriptionRequest)?.replacement
        if request.engine == .unassigned {
            // The job first: a crash in between leaves the old request, which is found again.
            if let existing {
                await forget(existing)
                states[id] = nil
            }
            do { try await library.markTranscriptionPending(id, request: request) } catch { throw .engineFailed("The library could not be updated.") }
        } else if existing?.request != request {
            try await replace(existing, of: id, with: request, origin)
        }
        return true
    }

    private func hasStarted(_ job: JobRecord) throws(TranscriptionError) -> Bool {
        switch states[job.recordingID]?.state {
        case .preparing?, .running?: return true
        default:
            return try readable { () throws(NoAccess) in
                if try store.hasWindows(job.id) { return true }
                return try store.result(for: job.id) != nil
            }
        }
    }

    /// Gives a queued job another answer. The job file first, as for a new job: a crash
    /// before the library knows is made good at the next launch. Needs the ledger lock.
    private func take(_ answer: ReplacementAnswer?, for job: JobRecord) async throws(TranscriptionError) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        let before = jobs[index]
        // At once in memory too: the running job saves its own record in between.
        jobs[index].request.replacement = answer
        do { try store.save(jobs[index]) } catch {
            jobs[index] = before
            throw .engineFailed("Transcription could not be changed. Check your free storage.")
        }
        do { try await library.markTranscriptionPending(job.recordingID, request: jobs[index].request) } catch {
            if let index = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[index].request.replacement = before.request.replacement
                try? store.save(jobs[index])
            }
            throw .engineFailed("The library could not be updated.")
        }
    }

    /// The recording ends as failed with the code `CANCELLED`. Its audio and any
    /// earlier transcript stay. A recording without an unfinished job is left alone,
    /// also when its transcript is being saved at this moment: then it completes.
    /// When the library no longer lists the recording, its job just goes: nothing
    /// failed, and after a restore `resumePending` finds the recording as it was.
    public func cancel(_ id: RecordingID) async {
        guard await orderIsRead() else { return }
        await lockLedger()
        defer { unlockLedger() }
        guard await restoreJobs() else { return }
        guard let job = jobs.first(where: { $0.recordingID == id }) else {
            if untold[id] != nil || unsaved[id] != nil, await isGone(id) {
                states[id] = nil
                removeEnded(id)
            }
            return
        }
        await end(job, code: TranscriptionFailureCode.cancelled, message: "Transcription was cancelled.")
    }

    public func dropJobIfDeleted(_ id: RecordingID) async {
        guard await orderIsRead() else { return }
        await lockLedger()
        defer { unlockLedger() }
        guard await restoreJobs() else { return }
        guard await isGone(id) else { return }
        if let job = jobs.first(where: { $0.recordingID == id }) { await dropNow(job) }
        if untold[id] != nil || unsaved[id] != nil {
            states[id] = nil
            removeEnded(id)
        }
    }

    public func resumePending() async {
        while await !orderIsRead() {
            owesRecovery = true
            // It can have become readable in this moment, and then no more is heard of it.
            guard await desk?.snapshot().isUnreadable == false else { return }
        }
        owesRecovery = false
        await lockLedger()
        guard await restoreJobs() else { return unlockLedger() }
        for record in untold.values { await tellLibrary(record) }
        let listed = try? await library.recordings()
        if let listed {
            // Deleted while their jobs waited.
            let ids = Set(listed.map(\.id))
            for job in jobs where !ids.contains(job.recordingID) { await dropNow(job) }
            for id in unsaved.keys where !ids.contains(id) { removeEnded(id) }
        }
        let recordings = listed ?? []
        for recording in recordings.sorted(by: { $0.date < $1.date }) {
            guard recording.transcription == .pending, !recording.audioOnly, untold[recording.id] == nil,
                  !jobs.contains(where: { $0.recordingID == recording.id })
            else { continue }
            let late = await outstandingRequest(for: recording)
            if let late {
                // Not written: the recording is found again next time.
                guard (try? await library.markTranscriptionPending(recording.id, request: late)) != nil else { continue }
                await outstanding?.took(late, for: recording.id)
            }
            guard let request = late ?? recording.transcriptionRequest, request.engine != .unassigned else { continue }
            let record = JobRecord(id: UUID(), recordingID: recording.id, request: request, sequence: nextSequence())
            // Without a job file the recording stays pending and is found again next time.
            guard (try? store.create(record)) != nil else {
                store.remove(record.id)
                continue
            }
            jobs.append(record)
            await join(record, .automatic)
        }
        await endUnanswered()
        unlockLedger()
        await finishSaved()
        await readinessChanged()
    }

    /// On screen the iPhone is unlocked, so what was refused before can be read. Who may run is
    /// told to the order, not here.
    public func setAppActive(_ active: Bool) async {
        guard active else { return }
        // Nothing else may be there to do that would try the speakers' job again.
        if hasNoAccess { Task { await resumePending() } } else if owesSpeakers { Task { await finishSaved() } }
    }

    public func jobState(for id: RecordingID) async -> TranscriptionJobState? { states[id]?.state }

    public func failureDetail(for id: RecordingID) async -> String? {
        if case .failed? = states[id]?.state { technical[id] } else { nil }
    }

    public func jobStates() async -> [RecordingID: TranscriptionJobState] { states.mapValues(\.state) }

    public func jobUpdates() async -> AsyncStream<TranscriptionJobUpdate> { updates.stream(bufferingNewest: 1024) }

    // MARK: - For the order

    public func savedJobs() async -> [SavedTranscription]? {
        await lockLedger()
        defer { unlockLedger() }
        guard await restoreJobs() else { return nil }
        return jobs.map { saved($0) } + unsaved.values.map { job in
            var saved = saved(job)
            if case .failed(let code, let message)? = job.outcome { saved.failure = failure(of: job, code, message) }
            return saved
        }
    }

    public func readiness(of ticket: WorkTicket) async -> WorkReadiness {
        // It has ended in this moment, and the order hears of it.
        guard let job = job(ticket) else { return .checking }
        do throws(NoAccess) {
            // Saved, or about to be. Both need no turn.
            if let result = try store.result(for: job.id) { return await isSaved(result, for: job) ? .saved : .checking }
        } catch {
            lostAccess()
            return .checking
        }
        let language = job.request.language
        // What can never run fails when its turn comes, with the reason.
        guard let engine = engine(job.request.engine), await engine.availability(language: language) == .needsSetup else { return .ready }
        observeSetup(of: engine, language)
        return .missing(await engine.requiredModel(language: language))
    }

    public func engine(of ticket: WorkTicket) -> WorkEngine? { job(ticket).flatMap { WorkEngine($0.request.engine) } }

    public func perform(_ ticket: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        (self.lease, isStuck) = (lease, false)
        await finishSaved()
        var end = WorkTurn.End.notReady(.checking)
        if let job = job(ticket) {
            runningJob = job.id
            do throws(Stop) { end = try await process(job) } catch { end = error.end }
            runningJob = nil
            // Until the order says what it waits for.
            if isLive(job), end != .notReady(.saved) { setState(.waiting(.queued), for: job) }
        }
        // It would be asked again at once otherwise.
        await tellingAccess?.value
        return WorkTurn(end, model: isStuck ? .stuck : loaded == nil ? .closed : .loaded)
    }

    public func hasModelToPrepare() async -> Bool { await toPrepare() != nil }

    private func toPrepare() async -> (engine: any TranscriptionEngine, note: String)? {
        guard let prepared, prepared.isCool(), let engine = engine(.parakeetV3), let key = await engine.preparationKey() else { return nil }
        // Apple does not say whether the system keeps it over an update of the app.
        let note = [key, environment.appVersion, environment.osVersion].joined(separator: "|")
        return prepared.read() == note ? nil : (engine, note)
    }

    public func prepareModel(_ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        (self.lease, isStuck) = (lease, false)
        guard loaded == nil, let (engine, note) = await toPrepare() else { return WorkTurn(.done, model: loaded == nil ? .closed : .loaded) }
        let key = "\(engine.id.rawValue)|\(await engine.loadKey(language: nil))"
        // Nothing may come between this check and the call, as in `load`.
        guard await gate.mayGoOn(lease) else { return WorkTurn(.gaveWay(losesProgress: false)) }
        do {
            let compute = try await bounded(seconds: tuning.loadLimitSeconds, engine: engine, job: nil, counted: false) { [gate, prepared] in
                try await engine.prepare(language: nil) {
                    guard await gate.mayGoOn(lease) else { return false }
                    // Before it: should the app end during it, no launch tries that again by itself.
                    prepared?.write(note)
                    return true
                }
            }
            loaded = LoadedEngine(engine: engine, key: key, compute: compute)
        } catch is NotNow {
            await free(engine)
            return WorkTurn(.gaveWay(losesProgress: false), model: isStuck ? .stuck : .closed)
        } catch {
            // The first job tries again and says what is wrong.
            if !(error is TimeLimitExceeded) { await free(engine) }
        }
        return WorkTurn(.done, model: isStuck ? .stuck : loaded == nil ? .closed : .loaded)
    }

    /// Every reason to stop lets a window end first, and the gate says so after it.
    public func interrupt(_ id: WorkJobID, for reason: WorkInterruption) async {}

    public func letGo(_ lease: HeavyWorkGate.Lease) async -> Bool {
        (self.lease, isStuck) = (lease, false)
        await unloadModel()
        return !isStuck
    }

    public func discard(_ ticket: WorkTicket) async -> Bool {
        await lockLedger()
        defer { unlockLedger() }
        guard await restoreJobs() else { return false }
        guard let job = job(ticket) else {
            guard let old = unsaved.values.first(where: { $0.id == ticket.id.rawValue }) else { return false }
            unsaved[old.recordingID] = nil
            // The library has yet to hear how it ended.
            if untold[old.recordingID]?.id == old.id { store.removeResult(old.id) } else { store.remove(old.id) }
            return true
        }
        await end(job, code: TranscriptionFailureCode.cancelled, message: "Transcription was cancelled.")
        return true
    }

    public func askAgain(_ ticket: WorkTicket) async -> Bool {
        guard let request = try? await library.recording(ticket.recordingID)?.transcriptionRequest, request.engine != .unassigned else { return false }
        return (try? await enqueue(ticket.recordingID, request: request)) != nil
    }

    private func job(_ ticket: WorkTicket) -> JobRecord? { jobs.first { $0.id == ticket.id.rawValue } }

    /// What the order says about the jobs that wait, in the words of this service.
    private func show(_ snapshot: WorkSnapshot) {
        if owesRecovery, !snapshot.isUnreadable {
            owesRecovery = false
            Task { await resumePending() }
        }
        let runs = snapshot.jobs.first { if case .waiting = $0.state { false } else if case .failed = $0.state { false } else { true } }
        for shown in snapshot.jobs where shown.kind == .transcription && shown.id.rawValue != runningJob {
            if shown.state == .preparing, let job = jobs.first(where: { $0.id == shown.id.rawValue }), states[job.recordingID]?.state != .completed {
                setState(.preparing, for: job)
            }
            // One that is saved, and stays only until the speakers' job is written, waits for nothing.
            guard case .waiting(let wait) = shown.state, let job = jobs.first(where: { $0.id == shown.id.rawValue }),
                  states[job.recordingID]?.state != .completed else { continue }
            let reason: TranscriptionWaitReason = switch wait {
            case .needsModel: .needsModelSetup
            case .paused, .lowPower, .leftApp, .endedBySystem: .appNotActive
            case .recording, .tooHot, .lowMemory: .deviceBusy
            // With nobody at work, a call that does not come back has the device.
            case .turn: runs?.kind == .transcription ? .queued : .deviceBusy
            case .needs, .checkingModel: .queued
            }
            setState(.waiting(reason), for: job)
        }
    }

    /// Asks the order to look again each time the model becomes ready.
    private func observeSetup(of engine: any TranscriptionEngine, _ language: String?) {
        let key = "\(engine.id.rawValue)|\(language ?? "")"
        guard setupObservers[key] == nil else { return }
        setupObservers[key] = Task { [weak self] in
            for await _ in await engine.readySignals(language: language) {
                guard let self else { return }
                await self.readinessChanged()
            }
            await self?.setupSignalsEnded(key)
        }
    }

    /// The next job that needs this setup listens anew.
    private func setupSignalsEnded(_ key: String) { setupObservers[key] = nil }

    /// How many languages the queue waits for setup of.
    var setupObserverCount: Int { setupObservers.count }

    // MARK: - One job

    /// The turn is over.
    private struct Stop: Error {
        /// Also when the job itself is over: the order has been told then.
        var end = WorkTurn.End.gaveWay(losesProgress: false)
    }

    /// Asked after every wait and right before every call of a model. The job is gone, or it waits
    /// from now on with what it has done.
    private func mayGoOn(_ job: JobRecord) async throws(Stop) {
        let isFirst = if let lease { await gate.mayGoOn(lease) } else { false }
        guard isFirst, isLive(job), !hasNoAccess else {
            notePause(job)
            throw Stop()
        }
    }

    private func process(_ job: JobRecord) async throws(Stop) -> WorkTurn.End {
        do throws(NoAccess) {
            if let transcript = try store.result(for: job.id) { return await finish(job, transcript) }
        } catch {
            lostAccess()
            throw Stop()
        }
        guard let engine = engine(job.request.engine) else {
            throw await fail(job, TranscriptionFailureCode.engineMissing, "This version of AvaNevis does not have the engine chosen for this recording.")
        }
        let language = job.request.language
        switch await engine.availability(language: language) {
        case .ready: break
        case .needsSetup: throw await needsSetup(job, engine)
        case .unsupportedLanguage:
            throw await fail(job, TranscriptionFailureCode.languageUnsupported, "\(engine.label) does not support this language.")
        case .unsupportedDevice(let reason):
            throw await fail(job, TranscriptionFailureCode.deviceUnsupported, reason)
        }

        let audioURL: URL
        do {
            // Deleted while it waited.
            guard try await library.recording(job.recordingID) != nil else { throw await drop(job) }
            // It may have been named or edited while the job waited.
            do {
                if let handwork = try await library.transcriptHandwork(for: job.recordingID),
                   let request = jobs.first(where: { $0.id == job.id })?.request, !Self.isAnswered(request, for: handwork) {
                    throw await fail(job, TranscriptionFailureCode.replacementNotConfirmed, Self.notConfirmed(request))
                }
            } catch LibraryError.notFound {
                throw await drop(job)
            } catch {
                throw await fail(job, TranscriptionFailureCode.saveFailed, "The saved transcript could not be read, so it was not replaced.", error)
            }
            audioURL = try await library.audioURL(for: job.recordingID)
        } catch {
            throw await failAudio(job, error)
        }
        let source: AudioWindowSource
        let audioIdentity: String
        do {
            source = try AudioWindowSource(url: audioURL, decoding: decoder)
            audioIdentity = try FileIdentity.of(audioURL)
        } catch {
            throw await failAudio(job, error)
        }

        let identity = await engine.identity(language: language)
        let binding = CheckpointBinding(audio: audioIdentity, engine: engine.id, identity: identity)
        guard isLive(job) else { throw Stop() }
        var checkpoint: Checkpoint
        do throws(NoAccess) { checkpoint = try store.checkpoint(job.id, binding: binding) } catch {
            lostAccess()
            throw Stop()
        }
        let total = source.sampleCount

        if checkpoint.position < total {
            // Much may have happened since the job was chosen.
            try await mayGoOn(job)
            try await countStart(job, atWindow: checkpoint.count)
            try await load(engine, for: job)
        }

        let limit = Self.timeLimitSeconds(audioDuration: source.duration)
        while checkpoint.position < total {
            try await mayGoOn(job)
            guard let compute = loaded?.compute else { throw Stop() }
            // From reading the audio to the checkpoint on disk, however it ends.
            let interval = Signposts.begin("transcription.window")
            defer { Signposts.end("transcription.window", interval) }
            await isRunning(job, Double(checkpoint.position) / Double(total))

            let window: PlannedWindow
            do {
                guard let next = try await source.window(from: checkpoint.position, evenedOut: engine.hearsEvenedSound) else { break }
                window = next
            } catch {
                throw await failAudio(job, error)
            }
            // Reading takes a moment, and nothing may be handed to the model for a job that is gone or has to wait.
            try await mayGoOn(job)
            let heard = try await transcribe(window, job: job, engine: engine, limit: limit)
            guard isLive(job) else { throw Stop() }

            let edge = Double(window.end) / Double(AudioWindow.sampleRate)
            let isLast = window.end >= total
            let record = WindowRecord(
                index: checkpoint.count,
                start: window.start,
                end: window.end,
                pieces: PieceAssembly.join(
                    previous: checkpoint.tail,
                    lookahead: checkpoint.lookahead,
                    following: heard.filter { isLast || $0.start < edge },
                    seam: Double(window.start) / Double(AudioWindow.sampleRate)
                ),
                lookahead: isLast ? [] : heard.filter { $0.start >= edge },
                binding: binding,
                compute: compute
            )
            do { try store.save(record, for: job.id) } catch {
                throw await fail(job, TranscriptionFailureCode.checkpointFailed, "Progress could not be saved. Check your free storage.", error)
            }
            checkpoint.append(record)
            let fraction = Double(checkpoint.position) / Double(total)
            setState(.running(fraction: fraction), for: job)
            await desk?.savedPiece(of: WorkJobID(rawValue: job.id), fraction: fraction)
        }

        // One compute answer for the whole transcript, or none when the parts differ.
        let compute = checkpoint.computes.count == 1 ? checkpoint.computes.first : nil
        let transcript = Transcript(
            segments: PieceAssembly.segments(from: checkpoint.pieces, withWords: engine.hasWordTimings),
            language: language,
            duration: source.duration,
            engineRun: EngineRun(
                engine: engine.id,
                engineLabel: engine.label,
                model: identity.model,
                modelRevision: identity.revision,
                requestedCompute: compute?.requested,
                actualCompute: compute?.actual,
                deviceModel: environment.deviceModel,
                osVersion: environment.osVersion,
                appVersion: environment.appVersion,
                // Whole seconds survive every date format the library may use.
                completedAt: Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
            )
        )
        guard isLive(job) else { throw Stop() }
        // Kept until the library has it: a crash from here on saves this very
        // transcript again and not a new one.
        do { try store.saveResult(transcript, for: job.id) } catch {
            throw await fail(job, TranscriptionFailureCode.checkpointFailed, "Progress could not be saved. Check your free storage.", error)
        }
        // After a cancel there is nothing to save, and `finish` finds that out.
        _ = await desk?.willSave(WorkJobID(rawValue: job.id))
        return await finish(job, transcript)
    }

    private func isRunning(_ job: JobRecord, _ fraction: Double) async {
        setState(.running(fraction: fraction), for: job)
        await desk?.isRunning(WorkJobID(rawValue: job.id), fraction: fraction)
    }

    private func needsSetup(_ job: JobRecord, _ engine: any TranscriptionEngine) async -> Stop {
        notePause(job)
        observeSetup(of: engine, job.request.language)
        return Stop(end: .notReady(.missing(await engine.requiredModel(language: job.request.language))))
    }

    /// Runs one window with a bounded number of tries.
    private func transcribe(_ window: PlannedWindow, job: JobRecord, engine: any TranscriptionEngine, limit: Int) async throws(Stop) -> [TimedPiece] {
        var attempt = 1
        while true {
            let used = secondsSpent[job.id, default: 0]
            do {
                let audio = window.audio
                let output = try await bounded(seconds: limit - used, engine: engine, job: job) { try await engine.transcribe(audio) }
                return try Self.recordingTime(output.pieces, of: window.audio)
            } catch {
                guard isLive(job) else { throw Stop() }
                if error is TimeLimitExceeded {
                    throw await fail(job, TranscriptionFailureCode.timeLimit, "Transcription took too long and was stopped. \(Self.hungAdvice)")
                }
                if error as? EngineFailure == .modelNotInstalled {
                    await unloadModel()
                    throw await needsSetup(job, engine)
                }
                // iOS takes the neural engine away from an app that leaves the
                // screen. That is a pause, not a failure.
                try await mayGoOn(job)
                attempt += 1
                guard attempt <= tuning.windowAttempts else {
                    try await pauseIfLeft(job, error)
                    throw await fail(job, TranscriptionFailureCode.engineFailed, "\(engine.label) could not transcribe this recording.", error)
                }
            }
        }
    }

    /// Off screen the system can refuse an engine that it had allowed. That is no failure either.
    private func pauseIfLeft(_ job: JobRecord, _ error: any Error) async throws(Stop) {
        guard EngineFailure.canComeFromLeaving(error), await desk?.isFailureOfLeaving(WorkJobID(rawValue: job.id)) == true else { return }
        notePause(job)
        throw Stop()
    }

    private static func recordingTime(_ pieces: [TimedPiece], of audio: AudioWindow) throws -> [TimedPiece] {
        var floor = 0.0
        return try pieces.map { piece in
            guard piece.start.isFinite, piece.end.isFinite else {
                throw EngineFailure.windowFailed("The engine returned an invalid time.")
            }
            var piece = piece
            let start = min(max(piece.start, floor), audio.duration)
            floor = start
            piece.end = audio.offset + min(max(piece.end, start), audio.duration)
            piece.start = audio.offset + start
            return piece
        }
    }

    /// The desktop's rule: an hour for up to 30 minutes of audio, in proportion
    /// for more, never over a day.
    static func timeLimitSeconds(audioDuration: TimeInterval) -> Int {
        guard audioDuration.isFinite else { return 3600 }
        return Int(min(86_400, 3600 * max(1, audioDuration / 1800)))
    }

    // MARK: - The model

    private func engine(_ id: EngineID) -> (any TranscriptionEngine)? {
        if let engine = engineInstances[id] { return engine }
        guard let registration = registrations.first(where: { $0.id == id }) else { return nil }
        let engine = registration.make()
        engineInstances[id] = engine
        return engine
    }

    private func load(_ engine: any TranscriptionEngine, for job: JobRecord) async throws(Stop) {
        let language = job.request.language
        let key = "\(engine.id.rawValue)|\(await engine.loadKey(language: language))"
        if loaded?.key == key { return }
        // The old model leaves memory before the new one enters.
        await unloadModel()
        guard await desk?.willLoad(WorkJobID(rawValue: job.id), with: WorkEngine(engine.id)) != false else {
            notePause(job)
            throw Stop()
        }
        // Nothing may come between this check and the call: a model must not start to load off
        // screen, during a recording, or beside one that did not leave.
        try await mayGoOn(job)
        guard !isStuck else {
            notePause(job)
            throw Stop()
        }
        setState(.preparing, for: job)
        do {
            let compute = try await bounded(seconds: tuning.loadLimitSeconds, engine: engine, job: job, counted: false) { [gate, lease] in
                try await engine.prepare(language: language) { if let lease { await gate.mayGoOn(lease) } else { false } }
            }
            loaded = LoadedEngine(engine: engine, key: key, compute: compute)
            if engine.id == .parakeetV3, let (_, note) = await toPrepare() { prepared?.write(note) }
        } catch {
            let hung = error is TimeLimitExceeded
            if !hung { await free(engine) }
            guard isLive(job) else { throw Stop() }
            if error is NotNow {
                notePause(job)
                throw Stop()
            }
            if error as? EngineFailure == .modelNotInstalled { throw await needsSetup(job, engine) }
            try await mayGoOn(job)
            if hung {
                throw await fail(job, TranscriptionFailureCode.modelLoadFailed, "\(engine.label) took too long to load. \(Self.hungAdvice)")
            }
            try await pauseIfLeft(job, error)
            throw await fail(job, TranscriptionFailureCode.modelLoadFailed, "\(engine.label) could not be loaded. Remove the model in Settings and set it up again if this keeps happening.", error)
        }
    }

    private func unloadModel() async {
        guard let engine = loaded?.engine else { return }
        loaded = nil
        await free(engine)
    }

    private func free(_ engine: any TranscriptionEngine) async {
        let call = BoundedCall(limit: tuning.unloadLimitSeconds)
        do { try await call.run(sleep: sleep) { await engine.unload() } } catch { abandon(engine, call) }
    }

    /// Gives up an engine that does not answer. Its memory comes back only when its last call ends,
    /// so until then the order lets nothing else load. After that, the next job gets a new instance.
    private func abandon(_ engine: any TranscriptionEngine, _ call: BoundedCall) {
        engineInstances[engine.id] = nil
        if loaded?.engine.id == engine.id { loaded = nil }
        isStuck = true
        Task.detached(priority: .utility) { [weak self, lease] in
            await call.waitForExit()
            // A load that ends late leaves a model behind.
            await engine.unload()
            if let lease { await self?.stuckCallEnded(lease) }
        }
    }

    private func stuckCallEnded(_ lease: HeavyWorkGate.Lease) async { await desk?.stuckCallEnded(lease) }

    private static let hungAdvice = "If other recordings keep waiting for the device, close AvaNevis and open it again."

    private func bounded<T: Sendable>(
        seconds: Int, engine: any TranscriptionEngine, job: JobRecord?, counted: Bool = true, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let call = BoundedCall(limit: seconds)
        currentCall = call
        defer {
            currentCall = nil
            if counted, let job, isLive(job) { secondsSpent[job.id, default: 0] += call.secondsUsed }
        }
        do { return try await call.run(sleep: sleep, work) } catch {
            if error is TimeLimitExceeded { abandon(engine, call) }
            throw error
        }
    }

    // MARK: - Starts

    /// Counts the first start of a job in each launch.
    private func countStart(_ job: JobRecord, atWindow window: Int) async throws(Stop) {
        guard startCounted.insert(job.id).inserted, let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        if jobs[index].startedAtWindow != window { jobs[index].starts = 0 }
        jobs[index].startedAtWindow = window
        jobs[index].starts += 1
        guard jobs[index].starts <= Self.maximumStarts else {
            throw await fail(job, TranscriptionFailureCode.repeatedlyInterrupted, "AvaNevis stopped several times at the same place in this recording.")
        }
        try? store.save(jobs[index])
    }

    /// The job stopped in good order: a later end of the app is not its fault. A job
    /// that was not started in this launch keeps its count.
    private func notePause(_ job: JobRecord) {
        guard startCounted.remove(job.id) != nil, let index = jobs.firstIndex(where: { $0.id == job.id }), jobs[index].starts > 0 else { return }
        jobs[index].starts = 0
        try? store.save(jobs[index])
    }

    // MARK: - Ends

    /// Transcripts that are finished and not saved, or saved while the speakers' job could not be
    /// written. They wait for no turn and no model.
    private func finishSaved() async {
        owesSpeakers = false
        for job in jobs where job.id != runningJob {
            do throws(NoAccess) {
                if let transcript = try store.result(for: job.id) { _ = await finish(job, transcript) }
            } catch { return lostAccess() }
        }
    }

    private func finish(_ job: JobRecord, _ transcript: Transcript) async -> WorkTurn.End {
        await lockLedger()
        defer { unlockLedger() }
        let over = Stop().end
        // With the answer it has now, which can be newer than the one it started with.
        guard let job = jobs.first(where: { $0.id == job.id }) else { return over }
        do {
            guard let recording = try await library.recording(job.recordingID) else {
                await dropNow(job)
                return over
            }
            // Saved just before a crash: only the job file was left.
            if !Self.isSaved(transcript, in: recording) {
                try await library.saveTranscript(transcript, for: job.recordingID, replacing: job.request.replacement)
            }
        } catch LibraryError.notFound {
            // Deleted since the question above.
            await dropNow(job)
            return over
        } catch LibraryError.replacementNotAnswered {
            await end(job, code: TranscriptionFailureCode.replacementNotConfirmed, message: Self.notConfirmed(job.request))
            return over
        } catch {
            // A save that failed in doubt may be in place all the same. Then it is not reported as lost.
            guard await isSaved(transcript, for: job) else {
                await end(job, code: TranscriptionFailureCode.saveFailed, message: "The transcript could not be saved. Check your free storage.", error, isFinished: true)
                return over
            }
        }
        // The speakers' job is on disk before this one goes. If it cannot be written, this one
        // stays, saved as it is, and tells of it again later.
        guard await desk?.transcriptWasSaved(for: job.recordingID) ?? false else {
            owesSpeakers = true
            setState(.completed, for: job)
            await readinessChanged()
            return .notReady(.saved)
        }
        await forget(job, .done)
        setState(.completed, for: job)
        return .done
    }

    private func isSaved(_ transcript: Transcript, for job: JobRecord) async -> Bool {
        guard let recording = try? await library.recording(job.recordingID) else { return false }
        return Self.isSaved(transcript, in: recording)
    }

    // MARK: The answer about the old transcript

    private static func isSaved(_ transcript: Transcript, in recording: Recording) -> Bool {
        recording.transcription == .completed && recording.engineRun == transcript.engineRun
    }

    private static func isAnswered(_ request: TranscriptionRequest, for handwork: TranscriptHandwork) -> Bool {
        handwork.isEmpty || request.replacement?.stamp == handwork.stamp
    }

    private static func notConfirmed(_ request: TranscriptionRequest) -> String {
        request.replacement == nil
            ? "Your edited transcript was kept. Start again to choose whether to keep or replace it."
            : "Your edited transcript changed, so it was kept. Start again to keep or replace it."
    }

    /// Ends the jobs that would replace hand-made things without an answer for them as they
    /// are now. Such a job must not wait either: nobody would ever be asked. When the library
    /// cannot say, the job stays, and is asked about again before it runs. Needs the ledger lock.
    private func endUnanswered() async {
        for job in jobs {
            guard let handwork = try? await library.transcriptHandwork(for: job.recordingID), !Self.isAnswered(job.request, for: handwork) else { continue }
            // Its own transcript is in place already, and was named since. Only the job file is left.
            let result: Transcript?
            do throws(NoAccess) { result = try store.result(for: job.id) } catch { return lostAccess() }
            if let result, let recording = try? await library.recording(job.recordingID), Self.isSaved(result, in: recording) { continue }
            await end(job, code: TranscriptionFailureCode.replacementNotConfirmed, message: Self.notConfirmed(job.request))
        }
    }

    private func fail(_ job: JobRecord, _ code: String, _ message: String, _ error: (any Error)? = nil) async -> Stop {
        await lockLedger()
        defer { unlockLedger() }
        if isLive(job) { await end(job, code: code, message: message, error) }
        return Stop()
    }

    private func failAudio(_ job: JobRecord, _ error: any Error) async -> Stop {
        await fail(job, TranscriptionFailureCode.audioUnreadable, "The audio of this recording could not be read.", error)
    }

    private func drop(_ job: JobRecord) async -> Stop {
        await lockLedger()
        defer { unlockLedger() }
        if isLive(job) { await dropNow(job) }
        return Stop()
    }

    /// The recording left the library: no failure is reported or stored. Needs the ledger lock.
    private func dropNow(_ job: JobRecord) async {
        await forget(job)
        states[job.recordingID] = nil
    }

    /// The library was read, and it does not list the recording.
    private func isGone(_ id: RecordingID) async -> Bool {
        do { return try await library.recording(id) == nil } catch { return false }
    }

    /// Ends a job as failed. Needs the ledger lock.
    /// - Parameter isFinished: Its transcript is on disk and only has to be saved. Whoever knows says so:
    ///   at this moment it may not be readable.
    private func end(_ job: JobRecord, code: String, message: String, _ error: (any Error)? = nil, isFinished: Bool = false) async {
        // Before the state is sent: whoever hears of it asks for this.
        technical[job.recordingID] = error.map(ErrorReason.technical)
        // Before anything is stored: a stored failure would be told to a restored recording.
        if await isGone(job.recordingID) { return await dropNow(job) }
        // Its transcript is in the library already, and nothing of it can end any more.
        if let result = try? store.result(for: job.id), await isSaved(result, for: job) {
            await forget(job, .done)
            return setState(.completed, for: job)
        }
        var record = job
        record.outcome = .failed(code: code, message: message)
        let kept = (try? store.save(record)) != nil
        if isFinished { unsaved[job.recordingID] = record }
        // The job leaves the queue first, so the pump cannot go on with it.
        withdraw(job)
        await tellOrder(job, code, message)
        let told = await tellLibrary(record)
        // Deleted in this moment.
        if told, await isGone(job.recordingID) {
            states[job.recordingID] = nil
            return removeEnded(job.recordingID)
        }
        // Neither place took it. This launch knows, the next one cannot.
        let warning = kept || told ? "" : " This could not be saved. Check your free storage, or it may start again when the app is next opened."
        setState(.failed(code: code, message: message + warning), for: job)
    }

    private func tellOrder(_ job: JobRecord, _ code: String, _ message: String?) async {
        await desk?.transcriptionEnded(WorkJobID(rawValue: job.id), code == TranscriptionFailureCode.cancelled ? .cancelled : .failed(failure(of: job, code, message)))
    }

    private func failure(of job: JobRecord, _ code: String, _ message: String?) -> WorkFailure {
        WorkFailure(code: code, message: message, technical: technical[job.recordingID], remedy: Self.cannotSucceed.contains(code) ? .none : .retry)
    }

    /// Tells the library how a job ended. When the library cannot be written the job
    /// file stays, and the next `resumePending`, in this launch or a later one, tells
    /// it again. Needs the ledger lock.
    @discardableResult
    private func tellLibrary(_ record: JobRecord) async -> Bool {
        guard case .failed(let code, let message)? = record.outcome else { return false }
        do {
            try await library.markTranscriptionFailed(record.recordingID, code: code, message: message)
        } catch LibraryError.notFound {
            // Deleted: there is nobody left to tell, and nothing to save.
            unsaved[record.recordingID] = nil
        } catch {
            untold[record.recordingID] = record
            return false
        }
        untold[record.recordingID] = nil
        if unsaved[record.recordingID]?.id != record.id { store.remove(record.id) }
        // The transcript that was there stays, so speakers can be found in it now.
        await desk?.readinessChanged(.speakers)
        return true
    }

    /// The same request would end the same way.
    private static let cannotSucceed: Set = [
        TranscriptionFailureCode.engineMissing, TranscriptionFailureCode.languageUnsupported, TranscriptionFailureCode.deviceUnsupported,
        TranscriptionFailureCode.replacementNotConfirmed,
    ]

    /// - Parameter result: `nil` when it was replaced, or its recording deleted.
    private func forget(_ job: JobRecord, _ result: WorkEnding.Result? = nil) async {
        withdraw(job)
        store.remove(job.id)
        await desk?.transcriptionEnded(WorkJobID(rawValue: job.id), result)
    }

    private func withdraw(_ job: JobRecord) {
        if runningJob == job.id { currentCall?.cancel() }
        jobs.removeAll { $0.id == job.id }
        savedFractions[job.id] = nil
        secondsSpent[job.id] = nil
        startCounted.remove(job.id)
    }

    // MARK: - Restore

    /// The order's own files could be read too. The first question has them read, and with them the
    /// jobs of this service: never ask under the ledger lock. Once read they stay so.
    private func orderIsRead() async -> Bool { await desk?.start() ?? true }

    private func requireOrder() async throws(TranscriptionError) {
        guard await orderIsRead() else { throw Self.noAccess }
    }

    /// The error for whoever asks for work while the saved jobs cannot be read.
    private func requireJobs() async throws(TranscriptionError) {
        guard await restoreJobs() else { throw Self.noAccess }
    }

    private func readable<Value>(_ read: () throws(NoAccess) -> Value) throws(TranscriptionError) -> Value {
        do throws(NoAccess) { return try read() } catch {
            lostAccess()
            throw Self.noAccess
        }
    }

    private static let noAccess = TranscriptionError.engineFailed(
        "Nothing was changed. Unfinished work can’t be read. Leave AvaNevis and open it again."
    )

    /// Nothing starts from here on, and what runs stops at the end of its window. The next opening
    /// reads everything again.
    private func lostAccess() {
        hasNoAccess = true
        tellAccess()
    }

    /// One after the other: the last thing said is what counts.
    private func tellAccess() {
        tellingAccess = Task { [before = tellingAccess] in
            await before?.value
            let canBeRead = !hasNoAccess
            await desk?.transcriptionsCanBeRead(canBeRead)
            if canBeRead { await readinessChanged() }
        }
    }

    /// Reads the job files once, and again after they could not be read. `false`: they cannot be
    /// read now, and nothing was changed. Needs the ledger lock.
    private func restoreJobs() async -> Bool {
        guard !restored || hasNoAccess else { return true }
        let saved: (jobs: [SavedJob], garbage: [UUID])
        do throws(NoAccess) { saved = try store.read() } catch {
            lostAccess()
            return false
        }
        if hasNoAccess {
            hasNoAccess = false
            tellAccess()
            // What could not be done meanwhile. It needs the lock too, so it comes after this.
            Task { await resumePending() }
        }
        // Everything since the first reading is known, and is on disk as well.
        guard !restored else { return true }
        restored = true
        try? FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        for id in saved.garbage { store.remove(id) }
        let records = saved.jobs.map(\.record)
        lastSequence = records.last?.sequence ?? 0
        for job in saved.jobs {
            var record = job.record
            // A crash while a job was being replaced leaves both. The newer counts.
            if records.contains(where: { $0.recordingID == record.recordingID && $0.sequence > record.sequence }) {
                store.remove(record.id)
                continue
            }
            if case .failed(let code, let message)? = record.outcome {
                // The app ended before everybody knew. The order is reading its files now and writes
                // it down. `resumePending` comes after that, tells the library and removes the job.
                var isTold = false
                if code == TranscriptionFailureCode.saveFailed, job.result != nil {
                    // On a read error it is kept: the library may be readable later.
                    if let recording = try? await library.recording(record.recordingID) {
                        // There is a transcript in the end.
                        if recording.transcription == .completed {
                            store.remove(record.id)
                            continue
                        }
                        isTold = recording.transcription != .pending
                    }
                    unsaved[record.recordingID] = record
                }
                await tellOrder(record, code, message)
                if !isTold { untold[record.recordingID] = record }
                continue
            }
            // On a read error the job is kept: the library may be readable later.
            do {
                guard let recording = try await library.recording(record.recordingID), !recording.audioOnly else {
                    store.remove(record.id)
                    continue
                }
                if job.savedSeconds > 0, recording.duration > 0 { savedFractions[record.id] = min(1, job.savedSeconds / recording.duration) }
                if !job.hasStarted, var late = await outstandingRequest(for: recording) {
                    late.replacement = record.request.replacement
                    // Not written: no job either, and `resumePending` looks at the recording again.
                    guard let new = await restore(record, asking: late) else { continue }
                    record = new
                } else if recording.transcription != .pending || recording.transcriptionRequest != record.request, job.result == nil {
                    try await library.markTranscriptionPending(record.recordingID, request: record.request)
                }
            } catch {}
            jobs.append(record)
            setState(.waiting(.queued), for: record)
        }
        await endUnanswered()
        return !hasNoAccess
    }

    /// A job from disk that has not started, with what was chosen since. `nil` when there is
    /// nothing to run. Needs the ledger lock.
    private func restore(_ old: JobRecord, asking request: TranscriptionRequest) async -> JobRecord? {
        let new = JobRecord(id: UUID(), recordingID: old.recordingID, request: request, sequence: nextSequence())
        // The new job first: after a crash in between the newer one counts. An old one that
        // stays would be put back in place of a request that nobody runs.
        if request.engine == .unassigned { store.remove(old.id) } else if (try? store.create(new)) == nil {
            store.remove(new.id)
            return nil
        }
        guard (try? await library.markTranscriptionPending(old.recordingID, request: request)) != nil else {
            store.remove(new.id)
            return nil
        }
        store.remove(old.id)
        await outstanding?.took(request, for: old.recordingID)
        return request.engine == .unassigned ? nil : new
    }

    private func nextSequence() -> Int {
        lastSequence += 1
        return lastSequence
    }

    // MARK: - State

    private func isLive(_ job: JobRecord) -> Bool { jobs.contains { $0.id == job.id } }

    private func setState(_ state: TranscriptionJobState, for job: JobRecord) {
        let update = TranscriptionJobUpdate(recordingID: job.recordingID, engine: job.request.engine, state: state)
        guard states[job.recordingID] != update else { return }
        states[job.recordingID] = update
        updates.send(update)
    }

    // MARK: - Ledger lock

    /// Everything that moves a job between the job files, the library and the
    /// queue happens under this lock, first come first served. An engine never
    /// runs under it.
    private func lockLedger() async {
        guard ledgerBusy else {
            ledgerBusy = true
            return
        }
        await withCheckedContinuation { ledgerWaiters.append($0) }
    }

    private func unlockLedger() {
        if ledgerWaiters.isEmpty {
            ledgerBusy = false
        } else {
            ledgerWaiters.removeFirst().resume()
        }
    }
}
