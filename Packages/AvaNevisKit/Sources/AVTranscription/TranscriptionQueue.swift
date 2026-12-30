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

/// What a running job does when the app is not active.
public enum TranscriptionActivityPolicy: Sendable {
    /// Stop after the current window and go on when the user returns. The default.
    case pauseWhenInactive
    /// Keep going. For an iPad app that stays visible beside another one; the app
    /// decides when that is the case.
    case continueWhenInactive
}

/// The resumable transcription queue.
///
/// One job runs at a time, in windows of about 30 seconds, with a durable
/// checkpoint after each. A job whose transcript is finished and only needs
/// saving goes before all others. While someone else holds the gate, the queue
/// waits for its turn on the side: its jobs show `deviceBusy`, and finished
/// transcripts are still saved. The queue holds the
/// `HeavyWorkGate` lease from before a model loads until it is unloaded. A job
/// runs only with the engine it was asked for: when that engine cannot run, the
/// job waits or fails, and never moves to another one.
///
/// A call into an engine that does not come back cannot be stopped, and its model
/// may stay in memory with it. Its job fails, and until the call ends the queue
/// keeps the lease and loads nothing: the other jobs wait as `deviceBusy`, stay on
/// disk, and run at the next launch at the latest.
public actor TranscriptionQueue: TranscriptionService {
    struct Registration: Sendable {
        var id: EngineID
        /// Called again when an engine hung and its instance had to be given up.
        var make: @Sendable () -> any TranscriptionEngine
    }

    struct Tuning: Sendable {
        /// Tries for one window. Any error the engine reports for a window counts
        /// as possibly passing, except a missing model and the time limit.
        var windowAttempts = 3
        /// How long a paused job keeps its model loaded, so that a quick look at
        /// another app does not cost a reload.
        var pausedModelRetention: Duration = .seconds(30)
        /// How long a job rests after a memory warning before it loads again.
        var memoryPressureRest: Duration = .seconds(10)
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
    /// Jobs whose engine needs setup. They are looked at again on a signal.
    private var parked: Set<UUID> = []
    private var secondsSpent: [UUID: Int] = [:]
    private var startCounted: Set<UUID> = []
    private var restored = false
    /// A saved job could not be read. Until all of them can be read again, no job is made,
    /// started or removed because of what the folder seems to hold.
    private(set) var hasNoAccess = false
    private var lastSequence = 0
    /// Choices of the person are counted when they are made, and an answer of an engine can hold
    /// one up. The latest that was taken for a recording.
    private var lastTurn = 0
    private var takenTurns: [RecordingID: Int] = [:]

    private var appActive: Bool
    private var activityPolicy: TranscriptionActivityPolicy

    private var pump: Task<Void, Never>?
    private var workChanged = false
    private var runningJob: UUID?
    private var currentCall: BoundedCall?
    private var loaded: LoadedEngine?
    private var lease: HeavyWorkGate.Lease?
    /// The queue's place in line while someone else has the gate.
    private var gateWaiter: (id: UUID, task: Task<Void, Never>)?
    /// The lease came from the line and no job has taken it up yet, so no model is loaded.
    private var leaseIsUnused = false
    /// The job whose engine is being asked whether it can run.
    private var askedAbout: UUID?
    /// Calls that were given up and have not ended yet.
    private var hungCalls = 0
    private var unloadRequested = false
    /// Asked for by a memory warning, and not only because the app is away.
    private var isShortOfMemory = false
    private var pausedUnload: Task<Void, Never>?
    private var setupObservers: [String: Task<Void, Never>] = [:]
    private var setupGeneration = 0

    private var ledgerBusy = false
    private var ledgerWaiters: [CheckedContinuation<Void, Never>] = []

    /// The queue with the engines of the app.
    ///
    /// - Parameters:
    ///   - parakeetEncoder: The encoder of the variant that `modelSetup` pins. With
    ///     another one, Parakeet jobs wait for setup and nothing is loaded.
    ///   - initiallyActive: `false`, until `setAppActive` says that the app is on screen: it
    ///     can have been launched in the background.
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
        activityPolicy: TranscriptionActivityPolicy = .pauseWhenInactive,
        initiallyActive: Bool = false,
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
            activityPolicy: activityPolicy,
            initiallyActive: initiallyActive,
            outstanding: outstanding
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
        activityPolicy: TranscriptionActivityPolicy = .pauseWhenInactive,
        initiallyActive: Bool = true,
        outstanding: (any OutstandingRequests)? = nil,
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
        self.activityPolicy = activityPolicy
        self.sleep = sleep
        self.now = now
        store = JobStore(root: directories.transcriptionJobs)
        appActive = initiallyActive
    }

    deinit {
        for observer in setupObservers.values { observer.cancel() }
        pausedUnload?.cancel()
        gateWaiter?.task.cancel()
        updates.finish()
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
            forget(done)
            existing = nil
        }
        defer { takenTurns[id] = turn }
        if let existing, existing.request == request {
            parked.remove(existing.id)
            wake()
        } else if let existing, existing.request.engine == request.engine, existing.request.language == request.language {
            try await take(request.replacement, for: existing)
            parked.remove(existing.id)
            wake()
        } else {
            try await replace(existing, of: id, with: request)
        }
        if let older { await outstanding?.took(older, for: id) }
    }

    /// A new job for a recording, in place of `existing`. Needs the ledger lock.
    private func replace(_ existing: JobRecord?, of id: RecordingID, with request: TranscriptionRequest) async throws(TranscriptionError) {
        let record = JobRecord(id: UUID(), recordingID: id, request: request, sequence: nextSequence())
        do { try store.create(record) } catch {
            store.remove(record.id)
            throw .engineFailed("Transcription could not be started. Check your free storage.")
        }
        do { try await library.markTranscriptionPending(id, request: request) } catch {
            store.remove(record.id)
            throw .engineFailed("The library could not be updated.")
        }
        if let existing { forget(existing) }
        if let old = untold.removeValue(forKey: id) { store.remove(old.id) }
        jobs.append(record)
        setState(.waiting(.queued), for: record)
        publishWaiting()
        wake()
    }

    public func enqueuePending(_ id: RecordingID, request: TranscriptionRequest?) async throws(TranscriptionError) -> TranscriptionRequest? {
        var request = request
        while true {
            let availability: EngineAvailability = if let request, request.engine != .unassigned {
                await availability(of: request.engine, language: request.language)
            } else { .ready }
            let now = try await handOver(id, believing: request, availability)
            if now.isSettled { return now.request }
            // It asks for something else by now, and that has to be looked at first.
            request = now.request
        }
    }

    /// One look under the ledger lock. Not settled: the recording asks for another request than
    /// the one whose `availability` is known, and nothing was done.
    private func handOver(
        _ id: RecordingID, believing request: TranscriptionRequest?, _ availability: EngineAvailability
    ) async throws(TranscriptionError) -> (request: TranscriptionRequest?, isSettled: Bool) {
        await lockLedger()
        defer { unlockLedger() }
        try await requireJobs()
        let recording = try await listed(id)
        guard !recording.audioOnly else { throw .audioOnlyRecording }
        if let existing = jobs.first(where: { $0.recordingID == id }) {
            if try !hasStarted(existing), let wanted = await outstandingRequest(for: recording), try await put(wanted, on: recording) {
                await outstanding?.took(wanted, for: id)
                return (wanted, true)
            }
            parked.remove(existing.id)
            wake()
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
        _ = try await put(wanted, on: recording)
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

        await lockLedger()
        defer { unlockLedger() }
        guard !Task.isCancelled else { throw .cancelled }
        // A later choice is in place, and this one is over.
        guard turn > takenTurns[id, default: 0] else { return true }
        try await requireJobs()
        guard try await put(request, on: try await listed(id)) else { return false }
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
    private func put(_ request: TranscriptionRequest, on recording: Recording) async throws(TranscriptionError) -> Bool {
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
                forget(existing)
                states[id] = nil
            }
            do { try await library.markTranscriptionPending(id, request: request) } catch { throw .engineFailed("The library could not be updated.") }
        } else if existing?.request != request {
            try await replace(existing, of: id, with: request)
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
        await lockLedger()
        defer { unlockLedger() }
        guard await restoreJobs() else { return }
        guard let job = jobs.first(where: { $0.recordingID == id }) else {
            if let old = untold[id], await isGone(id) {
                untold[id] = nil
                states[id] = nil
                store.remove(old.id)
            }
            return
        }
        await end(job, code: TranscriptionFailureCode.cancelled, message: "Transcription was cancelled.")
    }

    public func dropJobIfDeleted(_ id: RecordingID) async {
        await lockLedger()
        defer { unlockLedger() }
        guard await restoreJobs() else { return }
        guard await isGone(id) else { return }
        if let job = jobs.first(where: { $0.recordingID == id }) { dropNow(job) }
        if let old = untold.removeValue(forKey: id) {
            states[id] = nil
            store.remove(old.id)
        }
    }

    public func resumePending() async {
        await lockLedger()
        guard await restoreJobs() else { return unlockLedger() }
        for record in untold.values { await tellLibrary(record) }
        let listed = try? await library.recordings()
        if let listed {
            // Deleted while their jobs waited.
            let ids = Set(listed.map(\.id))
            for job in jobs where !ids.contains(job.recordingID) { dropNow(job) }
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
        }
        await endUnanswered()
        unlockLedger()
        parked.removeAll()
        publishWaiting()
        wake()
    }

    public func setAppActive(_ active: Bool) async {
        guard active != appActive else { return }
        appActive = active
        activityChanged()
        // On screen the iPhone is unlocked, so what was refused before can be read.
        if active, hasNoAccess { Task { await resumePending() } }
    }

    public func jobState(for id: RecordingID) async -> TranscriptionJobState? { states[id]?.state }

    public func failureDetail(for id: RecordingID) async -> String? {
        if case .failed? = states[id]?.state { technical[id] } else { nil }
    }

    public func jobStates() async -> [RecordingID: TranscriptionJobState] { states.mapValues(\.state) }

    public func jobUpdates() async -> AsyncStream<TranscriptionJobUpdate> { updates.stream(bufferingNewest: 1024) }

    // MARK: - For the app

    public func setActivityPolicy(_ policy: TranscriptionActivityPolicy) {
        activityPolicy = policy
        activityChanged()
    }

    /// Call on a memory warning, at any time. The model is unloaded at once when
    /// nothing is running, otherwise after the current window. A model that is just
    /// loading does one window first, so that repeated warnings cannot keep a job
    /// from ever getting on. The checkpoint stays, and an active job loads the model
    /// again after a short rest.
    public func handleMemoryPressure() {
        guard loaded != nil || pump != nil else { return }
        unloadRequested = true
        isShortOfMemory = true
        wake()
    }

    private func activityChanged() {
        if !isPaused {
            pausedUnload?.cancel()
            pausedUnload = nil
            parked.removeAll()
        } else {
            // Off screen nothing loads, so no place in line is needed.
            giveUpTurn()
        }
        publishWaiting()
        wake()
    }

    // MARK: - The pump

    private var isPaused: Bool { !appActive && activityPolicy == .pauseWhenInactive }

    /// Every change that could let a job run comes through here.
    private func wake() {
        workChanged = true
        guard pump == nil else { return }
        pump = Task(priority: .utility) { await self.runPump() }
    }

    private func runPump() async {
        while true {
            workChanged = false
            if let job = await nextRunnable() {
                runningJob = job.id
                await process(job)
                runningJob = nil
                continue
            }
            if workChanged { continue }
            await settleModel()
            if workChanged { continue }
            pump = nil
            return
        }
    }

    /// The first job that can run now. Jobs waiting for a model do not hold up
    /// the ones behind them.
    private func nextRunnable() async -> JobRecord? {
        guard !hasNoAccess else { return nil }
        // Only the save is left. That needs no model and no active app, so it waits
        // for no job that does.
        do throws(NoAccess) {
            for job in jobs where try store.result(for: job.id) != nil { return job }
        } catch {
            lostAccess()
            return nil
        }
        for job in jobs {
            guard isLive(job), !parked.contains(job.id), !isPaused else { continue }
            guard let engine = engine(job.request.engine) else {
                await fail(job, TranscriptionFailureCode.engineMissing, "This version of AvaNevis does not have the engine chosen for this recording.")
                continue
            }
            let generation = setupGeneration
            askedAbout = job.id
            let availability = await engine.availability(language: job.request.language)
            askedAbout = nil
            guard !hasNoAccess else { return nil }
            switch availability {
            case .ready:
                // Every other answer above and below needs no model.
                if hungCalls > 0 { continue }
                if isLive(job), !isPaused {
                    publishWaiting()
                    // In line, the round ends here: a slow answer about a job behind this one
                    // would hold up this one when its turn comes.
                    return gateWaiter == nil ? job : nil
                }
            case .needsSetup:
                await park(job, engine: engine, seen: generation)
            case .unsupportedLanguage:
                await fail(job, TranscriptionFailureCode.languageUnsupported, "\(engine.label) does not support this language.")
            case .unsupportedDevice(let reason):
                await fail(job, TranscriptionFailureCode.deviceUnsupported, reason)
            }
        }
        // After a change during this round, the next one decides: the place in line
        // is not given up too early.
        if !workChanged { stopWaitingForGate() }
        publishWaiting()
        return nil
    }

    private func park(_ job: JobRecord, engine: any TranscriptionEngine, seen generation: Int) async {
        // The model may have become ready while we were asking.
        guard generation == setupGeneration else {
            workChanged = true
            return
        }
        parked.insert(job.id)
        let key = "\(engine.id.rawValue)|\(job.request.language ?? "")"
        guard setupObservers[key] == nil else { return }
        let language = job.request.language
        setupObservers[key] = Task { [weak self] in
            for await _ in await engine.readySignals(language: language) {
                guard let self else { return }
                await self.setupChanged()
            }
            await self?.setupSignalsEnded(key)
        }
    }

    /// The next job that needs this setup listens anew.
    private func setupSignalsEnded(_ key: String) { setupObservers[key] = nil }

    /// How many languages the queue waits for setup of.
    var setupObserverCount: Int { setupObservers.count }

    private func setupChanged() {
        setupGeneration += 1
        parked.removeAll()
        wake()
    }

    /// Nothing can run now: keep the model for a short pause, otherwise free it.
    private func settleModel() async {
        if loaded != nil, isPaused, !hasNoAccess, !unloadRequested, jobs.contains(where: { !parked.contains($0.id) }) {
            guard pausedUnload == nil else { return }
            pausedUnload = Task { [weak self, sleep, delay = tuning.pausedModelRetention] in
                guard (try? await sleep(delay)) != nil else { return }
                await self?.pausedTooLong()
            }
            return
        }
        let hasToRest = isShortOfMemory && loaded != nil
        (unloadRequested, isShortOfMemory) = (false, false)
        await unloadModel()
        if hasToRest, lease != nil, await gate.isAwaited { try? await sleep(tuning.memoryPressureRest) }
        await releaseGate()
    }

    private func pausedTooLong() {
        pausedUnload = nil
        guard isPaused, loaded != nil else { return }
        unloadRequested = true
        wake()
    }

    // MARK: - One job

    private func process(_ job: JobRecord) async {
        do throws(NoAccess) {
            if let transcript = try store.result(for: job.id) { return await finish(job, transcript) }
        } catch { return lostAccess() }
        // Asked for during the last window of the job before.
        if unloadRequested, loaded != nil { return await restAfterMemoryPressure(job) }

        let audioURL: URL
        do {
            // Deleted while it waited.
            guard try await library.recording(job.recordingID) != nil else { return await drop(job) }
            // It may have been named or edited while the job waited.
            do {
                if let handwork = try await library.transcriptHandwork(for: job.recordingID),
                   let request = jobs.first(where: { $0.id == job.id })?.request, !Self.isAnswered(request, for: handwork) {
                    return await fail(job, TranscriptionFailureCode.replacementNotConfirmed, Self.notConfirmed(request))
                }
            } catch LibraryError.notFound {
                return await drop(job)
            } catch {
                return await fail(job, TranscriptionFailureCode.saveFailed, "The saved transcript could not be read, so it was not replaced.", error)
            }
            audioURL = try await library.audioURL(for: job.recordingID)
        } catch {
            return await failAudio(job, error)
        }
        let source: AudioWindowSource
        let audioIdentity: String
        do {
            source = try AudioWindowSource(url: audioURL, decoding: decoder)
            audioIdentity = try FileIdentity.of(audioURL)
        } catch {
            return await failAudio(job, error)
        }

        guard let engine = engine(job.request.engine) else { return }
        let language = job.request.language
        let identity = await engine.identity(language: language)
        let binding = CheckpointBinding(audio: audioIdentity, engine: engine.id, identity: identity)
        guard isLive(job) else { return }
        var checkpoint: Checkpoint
        do throws(NoAccess) { checkpoint = try store.checkpoint(job.id, binding: binding) } catch { return lostAccess() }
        let total = source.sampleCount

        var finishedWindows = 0
        if checkpoint.position < total {
            // Much may have happened since the job was chosen.
            guard mayGoOn(job), await holdGate(for: job) else { return }
            guard await countStart(job, atWindow: checkpoint.windows.count) else { return }
            guard await load(engine, for: job) else { return }
        }

        let limit = Self.timeLimitSeconds(audioDuration: source.duration)
        while checkpoint.position < total {
            guard mayGoOn(job) else { return }
            // Never before one window is done, or repeated warnings would leave a
            // job loading its model forever.
            if unloadRequested, finishedWindows > 0 {
                await restAfterMemoryPressure(job)
                return
            }
            guard let compute = loaded?.compute else { return }
            // From reading the audio to the checkpoint on disk, however it ends.
            let interval = Signposts.begin("transcription.window")
            defer { Signposts.end("transcription.window", interval) }
            setState(.running(fraction: Double(checkpoint.position) / Double(total)), for: job)

            let window: PlannedWindow
            do {
                guard let next = try await source.window(from: checkpoint.position, evenedOut: engine.hearsEvenedSound) else { break }
                window = next
            } catch {
                return await failAudio(job, error)
            }
            // Reading takes a moment, and nothing may be handed to the model for a job that is gone or has to wait.
            guard mayGoOn(job) else { return }
            guard let heard = await transcribe(window, job: job, engine: engine, limit: limit) else { return }
            guard isLive(job) else { return }

            let edge = Double(window.end) / Double(AudioWindow.sampleRate)
            let isLast = window.end >= total
            let record = WindowRecord(
                index: checkpoint.windows.count,
                start: window.start,
                end: window.end,
                pieces: PieceAssembly.join(
                    previous: checkpoint.tail,
                    lookahead: checkpoint.windows.last?.lookahead ?? [],
                    following: heard.filter { isLast || $0.start < edge },
                    seam: Double(window.start) / Double(AudioWindow.sampleRate)
                ),
                lookahead: isLast ? [] : heard.filter { $0.start >= edge },
                binding: binding,
                compute: compute
            )
            do { try store.save(record, for: job.id) } catch {
                return await fail(job, TranscriptionFailureCode.checkpointFailed, "Progress could not be saved. Check your free storage.", error)
            }
            checkpoint.append(record)
            finishedWindows += 1
            setState(.running(fraction: Double(checkpoint.position) / Double(total)), for: job)
        }

        // One compute answer for the whole transcript, or none when the parts differ.
        let computes = Set(checkpoint.windows.map(\.compute))
        let compute = computes.count == 1 ? computes.first : nil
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
        guard isLive(job) else { return }
        // Kept until the library has it: a crash from here on saves this very
        // transcript again and not a new one.
        do { try store.saveResult(transcript, for: job.id) } catch {
            return await fail(job, TranscriptionFailureCode.checkpointFailed, "Progress could not be saved. Check your free storage.", error)
        }
        await finish(job, transcript)
    }

    /// Runs one window with a bounded number of tries. `nil` when the job must not
    /// go on now; the reason has been dealt with.
    private func transcribe(_ window: PlannedWindow, job: JobRecord, engine: any TranscriptionEngine, limit: Int) async -> [TimedPiece]? {
        var attempt = 1
        while true {
            let used = secondsSpent[job.id, default: 0]
            do {
                let audio = window.audio
                let output = try await bounded(seconds: limit - used, engine: engine, job: job) { try await engine.transcribe(audio) }
                return try Self.recordingTime(output.pieces, of: window.audio)
            } catch {
                guard isLive(job) else { return nil }
                if error is TimeLimitExceeded {
                    await fail(job, TranscriptionFailureCode.timeLimit, "Transcription took too long and was stopped. \(Self.hungAdvice)")
                    return nil
                }
                if error as? EngineFailure == .modelNotInstalled {
                    notePause(job)
                    await unloadModel()
                    await park(job, engine: engine, seen: setupGeneration)
                    return nil
                }
                // iOS takes the neural engine away from an app that leaves the
                // screen. That is a pause, not a failure.
                guard mayGoOn(job) else { return nil }
                attempt += 1
                guard attempt <= tuning.windowAttempts else {
                    await fail(job, TranscriptionFailureCode.engineFailed, "\(engine.label) could not transcribe this recording.", error)
                    return nil
                }
            }
        }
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

    /// `false` when the gate was busy: the queue then has a place in line, and is
    /// woken when its turn comes.
    private func holdGate(for job: JobRecord) async -> Bool {
        leaseIsUnused = false
        if lease != nil { return true }
        lease = await gate.tryAcquire(owner: "transcription")
        if lease != nil { return isLive(job) }
        if mayGoOn(job) { waitForGate() }
        return false
    }

    private func waitForGate() {
        guard gateWaiter == nil else { return }
        let id = UUID()
        gateWaiter = (id, Task(priority: .utility) { [weak self, gate] in
            // Throws only when the place was given up.
            guard let lease = try? await gate.acquire(owner: "transcription") else { return }
            if let self { await self.gateGranted(lease, to: id) } else { await gate.release(lease) }
        })
    }

    private func gateGranted(_ granted: HeavyWorkGate.Lease, to id: UUID) async {
        // Given up in the same moment: back it goes.
        guard gateWaiter?.id == id, lease == nil else { return await gate.release(granted) }
        gateWaiter = nil
        lease = granted
        leaseIsUnused = true
        wake()
    }

    var isInLine: Bool { gateWaiter != nil }

    /// Nothing is under way, and nothing starts before the next change.
    var isAtRest: Bool { pump == nil }

    private func stopWaitingForGate() {
        gateWaiter?.task.cancel()
        gateWaiter = nil
    }

    /// The place in line, or the turn that has come and that nobody has used yet. Not left
    /// to the pump, which may be waiting for an engine's answer.
    private func giveUpTurn() {
        stopWaitingForGate()
        guard leaseIsUnused, let unused = lease else { return }
        leaseIsUnused = false
        lease = nil
        Task { [gate] in await gate.release(unused) }
    }

    private func releaseGate() async {
        // A hung call may still have its model in memory.
        guard hungCalls == 0, let lease else { return }
        self.lease = nil
        await gate.release(lease)
    }

    private func load(_ engine: any TranscriptionEngine, for job: JobRecord) async -> Bool {
        let language = job.request.language
        let key = "\(engine.id.rawValue)|\(await engine.loadKey(language: language))"
        if loaded?.key == key { return isLive(job) }
        // The old model leaves memory before the new one enters.
        await unloadModel()
        guard isLive(job) else { return false }
        // It did not leave. The job is chosen again when it has.
        if hungCalls > 0 {
            notePause(job)
            return false
        }
        // Nothing may come between this check and the call: a model must not start
        // to load off screen, or while saved jobs cannot be read.
        guard mayGoOn(job) else { return false }
        // Nothing is loaded, so an earlier memory warning is dealt with.
        (unloadRequested, isShortOfMemory) = (false, false)
        setState(.preparing, for: job)
        do {
            let compute = try await bounded(seconds: tuning.loadLimitSeconds, engine: engine, job: job, counted: false) {
                try await engine.prepare(language: language)
            }
            loaded = LoadedEngine(engine: engine, key: key, compute: compute)
            return isLive(job)
        } catch {
            let hung = error is TimeLimitExceeded
            if !hung { await free(engine) }
            guard isLive(job) else { return false }
            if error as? EngineFailure == .modelNotInstalled {
                notePause(job)
                await park(job, engine: engine, seen: setupGeneration)
            } else if !mayGoOn(job) {
                return false
            } else if hung {
                await fail(job, TranscriptionFailureCode.modelLoadFailed, "\(engine.label) took too long to load. \(Self.hungAdvice)")
            } else {
                await fail(job, TranscriptionFailureCode.modelLoadFailed, "\(engine.label) could not be loaded. Remove the model in Settings and set it up again if this keeps happening.", error)
            }
            return false
        }
    }

    private func unloadModel() async {
        pausedUnload?.cancel()
        pausedUnload = nil
        guard let engine = loaded?.engine else { return }
        loaded = nil
        await free(engine)
    }

    private func free(_ engine: any TranscriptionEngine) async {
        let call = BoundedCall(limit: tuning.unloadLimitSeconds)
        do { try await call.run(sleep: sleep) { await engine.unload() } } catch { abandon(engine, call) }
    }

    /// Gives up an engine that does not answer. Its memory comes back only when its
    /// last call ends, so until then nothing else is loaded. After that, the next
    /// job gets a new instance.
    private func abandon(_ engine: any TranscriptionEngine, _ call: BoundedCall) {
        engineInstances[engine.id] = nil
        if loaded?.engine.id == engine.id { loaded = nil }
        hungCalls += 1
        Task.detached(priority: .utility) { [weak self] in
            await call.waitForExit()
            // A load that ends late leaves a model behind.
            await engine.unload()
            await self?.hungCallEnded()
        }
    }

    private func hungCallEnded() {
        hungCalls -= 1
        wake()
    }

    private static let hungAdvice = "If other recordings keep waiting for the device, close AvaNevis and open it again."

    private func restAfterMemoryPressure(_ job: JobRecord) async {
        (unloadRequested, isShortOfMemory) = (false, false)
        notePause(job)
        await unloadModel()
        // A state set for a job that has gone would stay for ever.
        if isLive(job) { setState(.waiting(.deviceBusy), for: job) }
        // Before the gate is free: whoever waits for it would load the next model at once.
        try? await sleep(tuning.memoryPressureRest)
        await releaseGate()
    }

    private func bounded<T: Sendable>(
        seconds: Int, engine: any TranscriptionEngine, job: JobRecord, counted: Bool = true, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let call = BoundedCall(limit: seconds)
        currentCall = call
        defer {
            currentCall = nil
            if counted, isLive(job) { secondsSpent[job.id, default: 0] += call.secondsUsed }
        }
        do { return try await call.run(sleep: sleep, work) } catch {
            if error is TimeLimitExceeded { abandon(engine, call) }
            throw error
        }
    }

    // MARK: - Starts

    /// Counts the first start of a job in each launch. `false` when the job was
    /// given up.
    private func countStart(_ job: JobRecord, atWindow window: Int) async -> Bool {
        guard startCounted.insert(job.id).inserted, let index = jobs.firstIndex(where: { $0.id == job.id }) else { return isLive(job) }
        if jobs[index].startedAtWindow != window { jobs[index].starts = 0 }
        jobs[index].startedAtWindow = window
        jobs[index].starts += 1
        guard jobs[index].starts <= Self.maximumStarts else {
            await fail(job, TranscriptionFailureCode.repeatedlyInterrupted, "The app stopped several times at the same place in this recording.")
            return false
        }
        try? store.save(jobs[index])
        return true
    }

    /// The job stopped in good order: a later end of the app is not its fault. A job
    /// that was not started in this launch keeps its count.
    private func notePause(_ job: JobRecord) {
        guard startCounted.remove(job.id) != nil, let index = jobs.firstIndex(where: { $0.id == job.id }), jobs[index].starts > 0 else { return }
        jobs[index].starts = 0
        try? store.save(jobs[index])
    }

    /// Asked after every wait and right before every call of a model. `false`: the job is gone, or
    /// it waits from now on with what it has done.
    private func mayGoOn(_ job: JobRecord) -> Bool {
        guard isLive(job) else { return false }
        guard hasNoAccess || isPaused else { return true }
        notePause(job)
        setState(.waiting(isPaused ? .appNotActive : .queued), for: job)
        return false
    }

    // MARK: - Ends

    private func finish(_ job: JobRecord, _ transcript: Transcript) async {
        await lockLedger()
        defer { unlockLedger() }
        // With the answer it has now, which can be newer than the one it started with.
        guard let job = jobs.first(where: { $0.id == job.id }) else { return }
        do {
            guard let recording = try await library.recording(job.recordingID) else {
                return dropNow(job)
            }
            // Saved just before a crash: only the job file was left.
            if !Self.isSaved(transcript, in: recording) {
                try await library.saveTranscript(transcript, for: job.recordingID, replacing: job.request.replacement)
            }
        } catch LibraryError.notFound {
            // Deleted since the question above.
            return dropNow(job)
        } catch LibraryError.replacementNotAnswered {
            return await end(job, code: TranscriptionFailureCode.replacementNotConfirmed, message: Self.notConfirmed(job.request))
        } catch {
            // A save that failed in doubt may be in place all the same. Then it is not reported as lost.
            let saved = (try? await library.recording(job.recordingID)).flatMap(\.self).map { Self.isSaved(transcript, in: $0) } ?? false
            guard saved else {
                await end(job, code: TranscriptionFailureCode.saveFailed, message: "The transcript could not be saved. Check your free storage.", error)
                return
            }
        }
        forget(job)
        setState(.completed, for: job)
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
            : "Your edited transcript changed after you answered, so it was kept. Start again to choose whether to keep or replace it."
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

    private func fail(_ job: JobRecord, _ code: String, _ message: String, _ error: (any Error)? = nil) async {
        await lockLedger()
        defer { unlockLedger() }
        guard isLive(job) else { return }
        await end(job, code: code, message: message, error)
    }

    private func failAudio(_ job: JobRecord, _ error: any Error) async {
        await fail(job, TranscriptionFailureCode.audioUnreadable, "The audio of this recording could not be read.", error)
    }

    private func drop(_ job: JobRecord) async {
        await lockLedger()
        defer { unlockLedger() }
        guard isLive(job) else { return }
        dropNow(job)
    }

    /// The recording left the library: no failure is reported or stored. Needs the ledger lock.
    private func dropNow(_ job: JobRecord) {
        forget(job)
        states[job.recordingID] = nil
    }

    /// The library was read, and it does not list the recording.
    private func isGone(_ id: RecordingID) async -> Bool {
        do { return try await library.recording(id) == nil } catch { return false }
    }

    /// Ends a job as failed. Needs the ledger lock.
    private func end(_ job: JobRecord, code: String, message: String, _ error: (any Error)? = nil) async {
        // Before the state is sent: whoever hears of it asks for this.
        technical[job.recordingID] = error.map(ErrorReason.technical)
        // Before anything is stored: a stored failure would be told to a restored recording.
        if await isGone(job.recordingID) { return dropNow(job) }
        var record = job
        record.outcome = .failed(code: code, message: message)
        let kept = (try? store.save(record)) != nil
        // The job leaves the queue first, so the pump cannot go on with it.
        withdraw(job)
        let told = await tellLibrary(record)
        // Deleted in this moment. The job file has gone with it.
        if told, await isGone(job.recordingID) {
            states[job.recordingID] = nil
            return
        }
        // Neither place took it. This launch knows, the next one cannot.
        let warning = kept || told ? "" : " This could not be saved. Check your free storage, or it may start again when the app is next opened."
        setState(.failed(code: code, message: message + warning), for: job)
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
            // Deleted: there is nobody left to tell.
        } catch {
            untold[record.recordingID] = record
            return false
        }
        untold[record.recordingID] = nil
        store.remove(record.id)
        return true
    }

    private func forget(_ job: JobRecord) {
        withdraw(job)
        store.remove(job.id)
    }

    private func withdraw(_ job: JobRecord) {
        if runningJob == job.id { currentCall?.cancel() }
        jobs.removeAll { $0.id == job.id }
        parked.remove(job.id)
        secondsSpent[job.id] = nil
        startCounted.remove(job.id)
        // The answer about it may take long. The next round asks for the gate again.
        if askedAbout == job.id { giveUpTurn() }
        // It may have been the only job that the queue waits for the gate for.
        if gateWaiter != nil { wake() }
    }

    // MARK: - Restore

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
        "Unfinished transcriptions could not be read, so nothing was changed. Leave AvaNevis and open it again."
    )

    /// Nothing starts from here on, and what runs stops at the end of its window. The next opening
    /// reads everything again.
    private func lostAccess() {
        hasNoAccess = true
        giveUpTurn()
        wake()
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
            if record.outcome != nil {
                await tellLibrary(record)
                continue
            }
            // On a read error the job is kept: the library may be readable later.
            do {
                guard let recording = try await library.recording(record.recordingID), !recording.audioOnly else {
                    store.remove(record.id)
                    continue
                }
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

    private func publishWaiting() {
        for job in jobs {
            // The running job reports for itself.
            if job.id == runningJob { continue }
            let reason: TranscriptionWaitReason = if parked.contains(job.id) { .needsModelSetup }
                else if isPaused { .appNotActive }
                else if hungCalls > 0 || gateWaiter != nil { .deviceBusy }
                else { .queued }
            setState(.waiting(reason), for: job)
        }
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
