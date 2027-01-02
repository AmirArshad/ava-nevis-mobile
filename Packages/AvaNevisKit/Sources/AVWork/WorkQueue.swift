import AVCore
import Foundation

/// What the library says about a recording.
public enum WorkRecording: Hashable, Sendable {
    case gone, withoutTranscript, withTranscript
    /// It cannot be read now.
    case unknown
}

/// The one order of transcriptions, speakers and summaries, and the only scheduler: it alone
/// decides which jobs may run and in which order, tells the gate, and holds the gate for the
/// service that works.
///
/// The order files are the truth about speakers and summaries, `job.json` about a transcription.
/// A change is made on disk first. Nothing runs before everything saved could be read.
///
/// After the app is left a job runs only as part of a `BackgroundRun` that the system has granted, and
/// only with an engine that `OffScreenRules` allows. Everything else is held back until the app is
/// opened again.
public actor WorkQueue: WorkDesk {
    /// A job the app ended on this many times without a saved piece or an orderly stop is given up.
    static let maximumStarts = 5
    /// How long until a hot device is looked at again, should the system not say that it is cool.
    static let coolingPause = Duration.seconds(10)
    /// How long the gate stays taken after a model closed because memory ran short.
    static let memoryRest = Duration.seconds(10)
    /// How long a model stays loaded after the app is left.
    static let awayModelRetention = Duration.seconds(30)
    /// How long the end of a run waits for its model to close.
    static let closingTime = Duration.seconds(5)

    private struct Running {
        var id: WorkJobID
        var kind: WorkKind
        var lease: HeavyWorkGate.Lease
        var state = WorkState.preparing
        /// Saved in this turn. A model that loads does one piece first, whatever memory says.
        var pieces = 0
        /// One was handed on, or was loaded in this turn. It can have been closed again since.
        var hasModel: Bool
        /// What the step was told last, until nothing interrupts it any more.
        var interruption: WorkInterruption?
        /// Models can have changed since it was asked whether it is ready.
        var readinessIsOld = false
        /// The app was not on screen at some moment since the last piece.
        var wasOffScreen: Bool
    }

    private struct Kept {
        var kind: WorkKind
        var lease: HeavyWorkGate.Lease
    }

    private let gate: HeavyWorkGate
    private let store: WorkStore
    private let recording: @Sendable (RecordingID) async -> WorkRecording
    private let isTooHot: @Sendable () -> Bool
    private let heatNotices: NotificationCenter
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    /// `nil`: nothing ever goes on after the app is left.
    private let scheduler: (any RunScheduler)?
    private let rules: OffScreenRules
    private let changes = Broadcaster<WorkSnapshot>()
    private let ended = Broadcaster<WorkEnding>()

    private var performers: [WorkKind: any WorkPerformer] = [:]
    private var entries: [WorkJobID: WorkEntry] = [:]
    /// Transcriptions whose order file is from a later version of the app. The file is left alone.
    private var locked: Set<WorkJobID> = []
    private var readiness: [WorkJobID: WorkReadiness] = [:]
    /// The latest question about each job. An answer to an earlier one is out of date.
    private var questions: [WorkJobID: Int] = [:]
    /// Those with a question on its way. What `readiness` says of them may be out of date.
    private var unanswered: Set<WorkJobID> = []
    private var fractions: [WorkJobID: Double] = [:]
    private var transcripts: [RecordingID: Bool] = [:]
    private var engines: [WorkJobID: WorkEngine] = [:]
    /// Of the speakers that would follow a transcription, and the latest question about them.
    private var following = WorkFollowing.unknown
    private var followingQuestion = 0
    /// The transcription model can be prepared while nothing else is to do. It has the gate under this
    /// name, which is on no list.
    private var hasModelToPrepare = false
    private let preparation = WorkJobID()

    private var isRead = false
    /// The last try to read the files failed. Nothing runs, and nothing is thrown away.
    private var couldNotBeRead = false
    /// The same of the transcriptions' own files, as their service says.
    private var transcriptionsAreUnreadable = false
    private var reading: Task<Bool, Never>?
    /// Told by the service while the files were being read.
    private var joinedMeanwhile: [SavedTranscription] = []
    private var endedMeanwhile: Set<WorkJobID> = []
    private var failedMeanwhile: [WorkJobID: WorkFailure] = [:]
    /// A file that made no sense was set aside, now or earlier, and nobody has seen that yet.
    private var hasSetAside = false

    private var isActive = false
    private var isRecording = false
    private var isLowPower = false
    private var allowsLowPower = false
    /// What the person chose in Settings.
    private var mayWorkAway: Bool
    private var isHot = false
    private var isShortOfMemory = false

    private var pump: Task<Void, Never>?
    private var hasChanged = false
    private var acquiring: (id: WorkJobID, task: Task<HeavyWorkGate.Lease?, Never>)?
    private var running: Running?
    private var kept: Kept?
    /// With whether memory ran short: then the gate rests once the call is over.
    private var stuck: [HeavyWorkGate.Lease: Bool] = [:]
    private var stuckEndedEarly: Set<HeavyWorkGate.Lease> = []
    private var heatListener: HeatListener?
    private var heatWatch: Task<Void, Never>?
    private var awayPause: Task<Void, Never>?
    private var awayTooLong = false

    private var run: BackgroundRun?
    /// Over, and completed as soon as no model is in memory any more.
    private var endedRuns: [BackgroundRun] = []
    private enum Reason: Equatable {
        case personActed
        /// Speakers of a transcription in this run. They are over with it: nobody asked for another.
        case follows(UUID)
    }
    /// What may belong to a run, until it is known whether it can go on after leaving.
    private var candidates: [WorkJobID: Reason] = [:]
    /// Why jobs that went on after leaving stopped. Until the app is opened again.
    private var stopped: [WorkJobID: WorkWait] = [:]
    /// Their engine failed off screen. They are not tried there again before a piece was saved on
    /// screen, or it could go on like that for ever.
    private var failedOffScreen: Set<WorkJobID> = []
    /// Those that Low Power Mode stopped. "Continue anyway" is meant for them.
    private var stoppedByLowPower: Set<WorkJobID> = []

    private var wantedList = 0
    private var publishedList = 0
    private var isPublishing = false
    private var publishWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastSnapshot = WorkSnapshot()

    /// - Parameter recording: Must not wait for a service.
    /// - Parameters:
    ///   - scheduler: Asks the system for time after the app is left. `nil`: work pauses then.
    ///   - mayWorkAway: As in `setMayWorkAway`.
    public init(
        gate: HeavyWorkGate, directories: AppDirectories, scheduler: (any RunScheduler)? = nil, rules: OffScreenRules = OffScreenRules(),
        mayWorkAway: Bool = true, recording: @escaping @Sendable (RecordingID) async -> WorkRecording
    ) {
        self.init(
            gate: gate, store: WorkStore(root: directories.workQueue), scheduler: scheduler, rules: rules, mayWorkAway: mayWorkAway, recording: recording
        )
    }

    init(
        gate: HeavyWorkGate, store: WorkStore, scheduler: (any RunScheduler)? = nil, rules: OffScreenRules = OffScreenRules(), mayWorkAway: Bool = true,
        recording: @escaping @Sendable (RecordingID) async -> WorkRecording,
        isTooHot: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.thermalState == .critical },
        heatNotices: NotificationCenter = .default,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.gate = gate
        self.store = store
        self.scheduler = scheduler
        self.rules = rules
        self.mayWorkAway = mayWorkAway
        self.recording = recording
        self.isTooHot = isTooHot
        self.heatNotices = heatNotices
        self.sleep = sleep
        self.now = now
        // A start that failed may never be told in another way.
        gate.recording.whenOver { [weak self] in Task { await self?.changed() } }
    }

    deinit {
        heatWatch?.cancel()
        awayPause?.cancel()
        acquiring?.task.cancel()
        changes.finish()
        ended.finish()
    }

    // MARK: - Setting up

    /// Before `start`. A kind without a service is left alone, on disk too.
    public func connect(_ performer: any WorkPerformer, for kind: WorkKind) { performers[kind] = performer }

    /// Reads what is saved, once. `false`: a file could not be read. Then nothing was changed and
    /// nothing runs, and the next opening of the app reads everything again.
    @discardableResult
    public func start() async -> Bool {
        if isRead { return true }
        if let reading { return await reading.value }
        let task = Task {
            let result = await self.read()
            reading = nil
            couldNotBeRead = !result
            await changed()
            return result
        }
        reading = task
        return await task.value
    }

    private func read() async -> Bool {
        listenForHeat()
        // From here on the gate follows this order.
        await publish()
        let contents: WorkStore.Contents
        do throws(NoAccess) { contents = try store.read() } catch { return false }
        (joinedMeanwhile, endedMeanwhile, failedMeanwhile) = ([], [], [:])
        var saved: [SavedTranscription] = [], kept: [SavedTranscription] = []
        if let transcription = performers[.transcription] {
            guard let jobs = await transcription.savedJobs() else { return false }
            (saved, kept) = (jobs.filter { $0.failure == nil }, jobs.filter { $0.failure != nil })
        }
        var facts: [RecordingID: WorkRecording] = [:]
        for id in Set(contents.entries.map(\.recordingID) + (saved + kept).map(\.recordingID)) { facts[id] = await recording(id) }

        // No more waiting from here to the end.
        for job in joinedMeanwhile where !saved.contains(where: { $0.id == job.id }) { saved.append(job) }
        saved.removeAll { endedMeanwhile.contains($0.id) }
        for (id, fact) in facts where transcripts[id] == nil { note(fact, for: id) }
        let live = Set(saved.map(\.id))
        for var entry in contents.entries where performers[entry.kind] != nil {
            if entry.kind == .transcription {
                if live.contains(entry.id) {
                    // Its own file says that it is not over.
                    if entry.failure != nil {
                        entry.failure = nil
                        try? store.write(entry)
                    }
                } else if facts[entry.recordingID] == .gone || entry.failure == nil && failedMeanwhile[entry.id] == nil {
                    try? store.remove(entry.id)
                    continue
                } else if entry.failure == nil {
                    // The app ended before this heard of it. One without a file here is not listed:
                    // it failed before there was an order.
                    (entry.failure, entry.isPaused) = (failedMeanwhile[entry.id], false)
                    try? store.write(entry)
                }
            } else if facts[entry.recordingID] == .gone {
                try? store.remove(entry.id)
                continue
            }
            entries[entry.id] = entry
        }
        // The app ended in the middle of a dismissal, or the disk was too full for a file.
        for job in kept where entries[job.id] == nil && !contents.newer.contains(job.id) && facts[job.recordingID] != .gone {
            var entry = WorkEntry(id: job.id, recordingID: job.recordingID, kind: .transcription, origin: job.origin, position: end, asked: date)
            entry.failure = job.failure
            entries[job.id] = entry
            try? store.write(entry)
        }
        locked = live.intersection(contents.newer)
        // Which kind a damaged file is of cannot be told without the transcriptions.
        if performers[.transcription] != nil {
            for id in contents.damaged where !live.contains(id) {
                try? store.setAside(id)
            }
        }
        // The app ended between a job's file and its pieces.
        let known = Set(contents.entries.map(\.id) + contents.newer + contents.damaged)
        for id in contents.pieces where !known.contains(id) { try? store.removePieces(of: id) }
        for id in contents.pieces {
            guard let entry = entries[id] else { continue }
            // The app ended between that failure and the end of its pieces.
            if Self.isOfAnOlderText(entry) { try? store.removePieces(of: id) } else { fractions[id] = store.savedFraction(of: id) }
        }
        for name in contents.halfWritten { try? store.removeHalfWritten(name) }
        hasSetAside = store.hasSetAside
        isRead = true
        for job in saved.sorted(by: { $0.sequence < $1.sequence }) { join(job) }
        for entry in entries.values where entry.failure == nil { ask(entry.id) }
        askWhatFollows()
        askWhatToPrepare()
        return true
    }

    // MARK: - What the app tells

    /// Off screen only a granted run goes on. Coming back also reads again what could not be read.
    public func setAppActive(_ active: Bool) async {
        guard active != isActive else { return }
        isActive = active
        if !active { running?.wasOffScreen = true }
        awayPause?.cancel()
        (awayPause, awayTooLong) = (nil, false)
        // Nothing can be asked of the system any more for what the person did before.
        if active { stopped = [:] } else if run == nil { candidates = [:] }
        // A model of the system can have come or gone while the person was in Settings.
        if active { for entry in entries.values where entry.failure == nil && readiness[entry.id] != .ready { ask(entry.id) } }
        if active { askWhatToPrepare() }
        await changed()
        if active, couldNotBeRead { await start() }
    }

    /// From the first moment of a recording until it is saved.
    public func setRecording(_ isRecording: Bool) async {
        guard isRecording != self.isRecording else { return }
        self.isRecording = isRecording
        await changed()
    }

    /// Whether work may go on after the app is left, where the engine can. Off: everything pauses then and
    /// goes on at the return, and the system is asked for nothing. What runs on screen is not touched.
    public func setMayWorkAway(_ may: Bool) async {
        guard may != mayWorkAway else { return }
        mayWorkAway = may
        if may {
            // The person means what is there now, too, but for what they paused.
            for entry in inOrder where !entry.isPaused && !locked.contains(entry.id) { personActed(on: entry.id) }
        } else {
            candidates = [:]
            endRun(nil)
        }
        await changed()
    }

    public func setLowPower(_ isLowPower: Bool) async {
        guard isLowPower != self.isLowPower else { return }
        self.isLowPower = isLowPower
        await changed()
    }

    public func continueInLowPower() async {
        guard !allowsLowPower else { return }
        allowsLowPower = true
        for id in stoppedByLowPower { personActed(on: id) }
        stoppedByLowPower = []
        await changed()
    }

    /// The system is short of memory. The running piece is the last one for this load. Without a
    /// loaded model it does nothing.
    public func memoryWarning() async {
        // The model of a call that does not come back is still in memory.
        for lease in stuck.keys { stuck[lease] = true }
        guard running?.hasModel == true || kept != nil else { return }
        isShortOfMemory = true
        await changed()
    }

    public func recordingWasDeleted(_ id: RecordingID) async {
        let gone = entries.values.filter { $0.recordingID == id }
        for entry in gone where entry.kind != .transcription || entry.failure != nil { forget(entry.id) }
        transcripts[id] = nil
        await changed()
        for entry in gone where entry.failure == nil {
            guard await performers[entry.kind]?.discard(entry.ticket) == true else { continue }
            forget(entry.id)
        }
        await changed()
    }

    // MARK: - WorkQueueService

    public func snapshot() -> WorkSnapshot { makeSnapshot() }
    public func snapshots() -> AsyncStream<WorkSnapshot> { changes.stream(initial: makeSnapshot(), bufferingNewest: 1) }
    public func endings() -> AsyncStream<WorkEnding> { ended.stream(bufferingNewest: 256) }

    public func doNext(_ id: WorkJobID) async throws(WorkQueueError) {
        var entry = try unfinished(id)
        guard running?.id != id, nextID != id else {
            personActed(on: id)
            return await changed()
        }
        entry.position = WorkPlace.front(of: entries.values.filter { $0.failure == nil }.map(\.place))
        try save(entry)
        personActed(on: id)
        await changed()
    }

    public func pause(_ id: WorkJobID) async throws(WorkQueueError) {
        var entry = try unfinished(id)
        guard !entry.isPaused, !isSaving(id) else { return }
        entry.isPaused = true
        try save(entry)
        await changed()
    }

    public func resume(_ id: WorkJobID) async throws(WorkQueueError) {
        var entry = try unfinished(id)
        guard entry.isPaused || locked.contains(id) else { return }
        entry.isPaused = false
        try save(entry)
        personActed(on: id)
        await changed()
    }

    public func cancel(_ id: WorkJobID) async throws(WorkQueueError) {
        guard let entry = entries[id] else { throw .notThere }
        if entry.failure != nil { return try await dismiss(id) }
        // It is finished, not half made.
        guard !isSaving(id) else { return }
        if entry.kind != .transcription {
            do { try store.remove(id) } catch { throw .notSaved }
            end(id, .cancelled)
            await changed()
            _ = await performers[entry.kind]?.discard(entry.ticket)
        } else if await performers[.transcription]?.discard(entry.ticket) == true {
            // The service has told of it, as a rule.
            await transcriptionEnded(id, .cancelled)
        } else if entries[id] != nil, !isSaving(id) {
            throw .notSaved
        }
    }

    public func retry(_ id: WorkJobID) async throws(WorkQueueError) {
        guard var entry = entries[id], entry.failure != nil else { throw .notThere }
        if entry.kind == .transcription {
            // The new job takes this one's place on the list when it joins.
            guard await performers[.transcription]?.askAgain(entry.ticket) == true else { throw .notSaved }
            return
        }
        if let other = job(entry.kind, for: entry.recordingID, failed: false) {
            // It was asked for in another way since.
            personActed(on: other)
            return try await dismiss(id)
        }
        (entry.failure, entry.starts, entry.isPaused) = (nil, 0, false)
        entry.request.once = nil
        entry.position = end
        try save(entry)
        personActed(on: id)
        ask(id)
        await changed()
    }

    public func dismiss(_ id: WorkJobID) async throws(WorkQueueError) {
        guard let entry = entries[id], entry.failure != nil else { throw .notThere }
        do { try store.remove(id) } catch { throw .notSaved }
        forget(id)
        // Its service can still have the finished text. Not before: a row that stays could then not
        // save it any more. An end of the app in between brings the row back.
        if entry.kind == .transcription { _ = await performers[.transcription]?.discard(entry.ticket) }
        await changed()
    }

    public func setAsideWasSeen() async {
        guard hasSetAside else { return }
        // Not written: it is said once more after a restart.
        try? store.setAsideWasSeen()
        hasSetAside = false
        await changed()
    }

    /// A job that may still run.
    private func unfinished(_ id: WorkJobID) throws(WorkQueueError) -> WorkEntry {
        guard let entry = entries[id], entry.failure == nil else { throw .notThere }
        return entry
    }

    // MARK: - WorkDesk

    @discardableResult
    public func add(_ kind: WorkKind, for id: RecordingID, _ request: WorkRequest, origin: WorkOrigin) async -> WorkJobID {
        await start()
        if let existing = job(kind, for: id, failed: false) {
            if origin == .person, var entry = entries[existing], entry.origin == .automatic {
                // One that nobody asked for may go without a word, and this one may not any more.
                entry.origin = .person
                if running?.id == existing { running?.readinessIsOld = true } else { entry.request = request }
                do { try save(entry) } catch { entries[existing] = entry }
                ask(existing)
            }
            if origin == .person {
                personActed(on: existing)
                await changed()
            }
            return existing
        }
        let entry = WorkEntry(id: WorkJobID(), recordingID: id, kind: kind, origin: origin, position: end, asked: date, request: request)
        let failed = entries.values.filter { $0.recordingID == id && $0.kind == kind }
        do {
            guard isRead else { throw NotRead() }
            try store.write(entry)
            entries[entry.id] = entry
        } catch {
            entries[entry.id] = entry
            // Only in memory: no job ever runs that a restart would forget.
            fail(entry.id, WorkFailure(
                code: isRead ? "WORK_NOT_SAVED" : "WORK_NOT_READ",
                message: isRead ? "It could not be started. Check your free storage."
                    : "Not started. Saved work can’t be read. Leave AvaNevis and open it again.",
                technical: isRead ? ErrorReason.technical(error) : nil, remedy: .retry
            ), isWritten: false)
        }
        for old in failed { forget(old.id) }
        if entries[entry.id]?.failure == nil {
            if origin == .person { personActed(on: entry.id) }
            ask(entry.id)
        }
        await lookAt(id)
        await changed()
        return entry.id
    }

    private struct NotRead: Error {}

    public func job(_ kind: WorkKind, for id: RecordingID) -> WorkJobID? {
        job(kind, for: id, failed: false) ?? job(kind, for: id, failed: true)
    }

    private func job(_ kind: WorkKind, for id: RecordingID, failed: Bool) -> WorkJobID? {
        entries.values.first { $0.recordingID == id && $0.kind == kind && ($0.failure != nil) == failed }?.id
    }

    public func request(of id: WorkJobID) -> WorkRequest? { entries[id]?.request }

    public func setRequest(_ request: WorkRequest, of id: WorkJobID) throws(WorkQueueError) {
        var entry = try unfinished(id)
        guard entry.request != request else { return }
        entry.request = request
        try save(entry)
    }

    public func readinessChanged(_ kind: WorkKind) async {
        if running?.kind == kind { running?.readinessIsOld = true }
        if kind == .speakers { askWhatFollows() }
        if kind == .transcription { askWhatToPrepare() }
        for entry in entries.values where entry.kind == kind && entry.failure == nil { ask(entry.id) }
    }

    public func willLoad(_ id: WorkJobID, with engine: WorkEngine?) async -> Bool {
        // It can have been chosen in this moment, and may not be one that works after leaving.
        if entries[id] != nil, engines[id] != engine {
            engines[id] = engine
            await changed()
        }
        guard var entry = entries[id], entry.failure == nil else { return false }
        if running?.id == id {
            // This would be the second model of the turn. The gate rests before it, as before any other.
            guard !isShortOfMemory else { return false }
            running?.hasModel = true
        }
        guard entry.kind != .transcription else { return true }
        guard entry.starts < Self.maximumStarts else {
            fail(id, WorkFailure(
                code: "REPEATEDLY_INTERRUPTED", message: "AvaNevis stopped several times while working on this.", remedy: .retry
            ))
            await changed()
            return false
        }
        entry.starts += 1
        // Not written: it runs all the same, and an end of the app is not counted.
        try? save(entry)
        return true
    }

    public func isFailureOfLeaving(_ id: WorkJobID) async -> Bool {
        guard running?.id == id, running?.wasOffScreen == true, entries[id]?.failure == nil, entries[id] != nil,
              engines[id].map(rules.canBeTakenAway) != false else { return false }
        // Also when the app was opened before the error arrived: until a piece is saved on screen, the
        // same one would fail again after the next leaving.
        failedOffScreen.insert(id)
        // The next turn begins on screen, and there an error counts.
        guard !isActive else {
            await changed()
            return true
        }
        // The others would only find out the same.
        for other in run?.unfinished ?? [] where engines[other] == engines[id] { stopped[other] = .endedBySystem }
        await changed()
        return true
    }

    public func wasAskedFor(_ id: WorkJobID) async {
        if var entry = entries[id], entry.failure == nil, entry.origin == .automatic {
            entry.origin = .person
            // Not written: it runs all the same.
            do { try save(entry) } catch { entries[id] = entry }
        }
        personActed(on: id)
        await changed()
    }

    public func isRunning(_ id: WorkJobID, fraction: Double?) async { await report(id, .running(fraction: fraction)) }

    public func pieces(of id: WorkJobID) -> Data? { entries[id] == nil ? nil : store.pieces(of: id) }

    public func savePieces(_ pieces: Data, of id: WorkJobID) -> Bool {
        // Of a job that is over they would stay for ever.
        guard running?.id == id, let entry = entries[id], entry.failure == nil else { return false }
        do { try store.write(pieces: pieces, of: id) } catch { return false }
        return true
    }

    public func savedPiece(of id: WorkJobID, fraction: Double?) async {
        guard running?.id == id else { return }
        running?.pieces += 1
        running?.wasOffScreen = !isActive
        fractions[id] = fraction
        if isActive { failedOffScreen.remove(id) }
        resetStarts(id)
        await report(id, .running(fraction: fraction))
    }

    public func finishedPiece(of id: WorkJobID, fraction: Double?) async {
        guard running?.id == id else { return }
        running?.pieces += 1
        running?.wasOffScreen = !isActive
        await report(id, .running(fraction: fraction))
    }

    public func willSave(_ id: WorkJobID) async -> Bool {
        guard running?.id == id, entries[id]?.failure == nil, entries[id] != nil else { return false }
        await report(id, .saving)
        return true
    }

    private func report(_ id: WorkJobID, _ state: WorkState) async {
        guard running?.id == id, running?.state != .saving else { return }
        running?.state = state
        if case .running(let fraction?) = state { run?.moved(id, to: fraction) }
        await changed()
    }

    public func stuckCallEnded(_ lease: HeavyWorkGate.Lease) async {
        guard let wasShortOfMemory = stuck.removeValue(forKey: lease) else {
            // The turn that it belongs to has not been told of yet.
            if running?.lease == lease || kept?.lease == lease { stuckEndedEarly.insert(lease) }
            return
        }
        guard wasShortOfMemory else { return await gate.release(lease) }
        isShortOfMemory = true
        // On the side: the service goes on meanwhile.
        Task { await release(lease) }
    }

    public func transcriptionJoined(_ job: SavedTranscription) async {
        guard isRead else { return joinedMeanwhile.append(job) }
        join(job)
        ask(job.id)
        await lookAt(job.recordingID)
        await changed()
    }

    public func transcriptionsCanBeRead(_ canBeRead: Bool) async {
        transcriptionsAreUnreadable = !canBeRead
        await changed()
        // On the side: the first reading asks the service, which may be waiting for this call.
        if canBeRead, couldNotBeRead { Task { await start() } }
    }

    /// Needs everything to be read. Its file comes last: without one it runs all the same, at the
    /// end after a restart.
    private func join(_ job: SavedTranscription) {
        fractions[job.id] = job.savedFraction
        // The library knew of it a moment earlier, and speakers can have been turned away in between.
        if let speakers = self.job(.speakers, for: job.recordingID, failed: false) {
            if running?.id == speakers { running?.readinessIsOld = true } else { ask(speakers) }
        }
        guard entries[job.id] == nil else { return }
        let entry = WorkEntry(id: job.id, recordingID: job.recordingID, kind: .transcription, origin: job.origin, position: end, asked: date)
        entries[job.id] = entry
        if !locked.contains(job.id) { try? store.write(entry) }
        // The newer one counts, whatever became of the one before.
        for old in entries.values where old.kind == .transcription && old.recordingID == job.recordingID && old.id != job.id { forget(old.id) }
    }

    public func transcriptWasSaved(for id: RecordingID) async -> Bool {
        guard isRead else { return false }
        transcripts[id] = true
        if let speakers = performers[.speakers], job(.speakers, for: id, failed: false) == nil,
           await speakers.isWantedUnasked(for: id), job(.speakers, for: id, failed: false) == nil {
            let summary = entries.values.first { $0.kind == .summary && $0.recordingID == id && $0.failure == nil }
            let entry = WorkEntry(id: WorkJobID(), recordingID: id, kind: .speakers, origin: .automatic, position: summary?.position ?? end, asked: date)
            do { try store.write(entry) } catch { return false }
            entries[entry.id] = entry
            if let run, let transcription = job(.transcription, for: id, failed: false), run.unfinished.contains(transcription) {
                candidates[entry.id] = .follows(run.id)
            }
            ask(entry.id)
        }
        // What failed for an earlier transcript says nothing about this one.
        for old in entries.values where old.recordingID == id && old.failure != nil { forget(old.id) }
        await changed()
        return true
    }

    public func transcriptionEnded(_ id: WorkJobID, _ result: WorkEnding.Result?) async {
        if !isRead {
            endedMeanwhile.insert(id)
            if case .failed(let failure)? = result { failedMeanwhile[id] = failure }
        }
        guard entries[id] != nil, entries[id]?.failure == nil else { return }
        if case .failed(let failure)? = result {
            fail(id, failure)
        } else {
            // A file that stays goes at the next start: there is no transcription for it.
            if !locked.contains(id) { try? store.remove(id) }
            if let result { end(id, result) } else { forget(id) }
        }
        await changed()
    }

    // MARK: - Entries

    private var date: Date { Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)) }

    private var end: Int { WorkPlace.end(of: entries.values.map(\.place)) }

    private var inOrder: [WorkEntry] {
        timesSorted += 1
        return entries.values.filter { $0.failure == nil }.sorted(by: WorkEntry.inOrder)
    }

    /// Whether `inOrder` has any, without putting them in order.
    private var hasUnfinished: Bool { entries.values.contains { $0.failure == nil } }

    /// For the tests: what is shown must not sort the list again for each job.
    private(set) var timesSorted = 0

    /// The first that nothing of its own holds back, beside the running one.
    private var nextID: WorkJobID? { next(in: inOrder) }

    /// - Parameter order: `inOrder`, which is put in order once by whoever needs it for more than this.
    private func next(in order: [WorkEntry]) -> WorkJobID? { order.first { $0.id != running?.id && ownHolds(on: $0).isEmpty }?.id }

    private func isSaving(_ id: WorkJobID) -> Bool { running?.id == id && running?.state == .saving }

    /// The disk first: what cannot be written is not changed.
    private func save(_ entry: WorkEntry) throws(WorkQueueError) {
        guard isRead, !locked.contains(entry.id) else { throw .notSaved }
        do { try store.write(entry) } catch { throw .notSaved }
        entries[entry.id] = entry
    }

    private func resetStarts(_ id: WorkJobID) {
        guard var entry = entries[id], entry.starts > 0 else { return }
        entry.starts = 0
        try? save(entry)
        // Not written: the next saved piece or stop tries again.
    }

    /// Its finished pieces are of a text that is not there any more, so a new try begins anew. After
    /// every other failure it can go on with them.
    private static func isOfAnOlderText(_ entry: WorkEntry) -> Bool {
        entry.kind == .summary && entry.failure.flatMap(SummaryFailure.init) == .transcriptChanged
    }

    private func fail(_ id: WorkJobID, _ failure: WorkFailure, isWritten: Bool = true) {
        guard var entry = entries[id], entry.failure == nil else { return }
        let job = shown(entry, state: .failed(failure))
        entry.failure = failure
        entry.isPaused = false
        if isWritten, !locked.contains(id) { try? store.write(entry) }
        // Also when it could not be written: this launch does not run it again.
        entries[id] = entry
        if Self.isOfAnOlderText(entry) {
            try? store.removePieces(of: id)
            fractions[id] = nil
        }
        run?.ended(id, isDone: false)
        candidates[id] = nil
        ended.send(WorkEnding(job: job, result: .failed(failure)))
    }

    /// Off the list, with the news of it.
    private func end(_ id: WorkJobID, _ result: WorkEnding.Result) {
        guard let entry = entries[id] else { return }
        ended.send(WorkEnding(job: shown(entry, state: state(of: entry, first: runnable.first?.id)), result: result))
        run?.ended(id, isDone: result == .done)
        forget(id)
    }

    private func forget(_ id: WorkJobID) {
        if entries.removeValue(forKey: id) != nil, !locked.contains(id) { try? store.remove(id) }
        readiness[id] = nil
        questions[id] = nil
        unanswered.remove(id)
        fractions[id] = nil
        locked.remove(id)
        engines[id] = nil
        run?.ended(id, isDone: false)
        candidates[id] = nil
        stopped[id] = nil
        failedOffScreen.remove(id)
        stoppedByLowPower.remove(id)
    }

    private func note(_ fact: WorkRecording, for id: RecordingID) {
        switch fact {
        case .withTranscript: transcripts[id] = true
        case .withoutTranscript: transcripts[id] = false
        case .gone, .unknown: transcripts[id] = nil
        }
    }

    private func lookAt(_ id: RecordingID) async {
        guard transcripts[id] != true else { return }
        let fact = await recording(id)
        if transcripts[id] != true { note(fact, for: id) }
    }

    /// Asks on the side: an answer can take long and must not hold up the others.
    private func ask(_ id: WorkJobID) {
        guard let entry = entries[id], let performer = performers[entry.kind] else { return }
        let question = questions[id, default: 0] + 1
        questions[id] = question
        unanswered.insert(id)
        Task { [weak self] in
            let answer = await performer.readiness(of: entry.ticket)
            // After it: that waits until a choice is settled.
            let engine = await performer.engine(of: entry.ticket)
            await self?.answered(answer, engine, to: question, about: id)
        }
    }

    private func askWhatFollows() {
        guard scheduler != nil, let speakers = performers[.speakers] else { return following = .nothing }
        followingQuestion += 1
        Task { [weak self, question = followingQuestion] in
            let answer = await speakers.followsUnasked()
            await self?.follows(answer, to: question)
        }
    }

    private func askWhatToPrepare() {
        guard let transcription = performers[.transcription] else { return }
        Task { [weak self] in
            let answer = await transcription.hasModelToPrepare()
            await self?.canPrepare(answer)
        }
    }

    private func canPrepare(_ answer: Bool) async {
        guard answer != hasModelToPrepare else { return }
        hasModelToPrepare = answer
        await changed()
    }

    /// Only on screen, and only while no job could run. Everything that holds back a job holds it back,
    /// and Low Power Mode does too: nobody asked for it. A job whose answer is still on its way may run
    /// in a moment.
    private var mayPrepare: Bool {
        hasModelToPrepare && isRead && isActive && !isLowPower && commonHolds.isEmpty && stuck.isEmpty && runnable.isEmpty
            && !entries.values.contains { $0.failure == nil && unanswered.contains($0.id) && !$0.isPaused }
    }

    private func follows(_ answer: WorkFollowing, to question: Int) async {
        guard question == followingQuestion, answer != following else { return }
        following = answer
        await changed()
    }

    private func answered(_ answer: WorkReadiness, _ engine: WorkEngine?, to question: Int, about id: WorkJobID) async {
        guard questions[id] == question, entries[id] != nil else { return }
        unanswered.remove(id)
        readiness[id] = answer
        // The running one keeps the engine that it loaded.
        if running?.id != id { engines[id] = engine }
        await changed()
    }

    // MARK: - Who may run

    /// What holds back every job. Memory only when the running job has saved a piece since its
    /// model was loaded, or repeated warnings could keep it from ever getting on.
    private var commonHolds: [WorkWait] {
        var holds: [WorkWait] = []
        // The gate knows first. Without its word the pump would ask it again and again.
        if isRecording || gate.recording.isOn { holds.append(.recording) }
        if isHot { holds.append(.tooHot) }
        if isShortOfMemory, running.map({ $0.pieces > 0 }) ?? true { holds.append(.lowMemory) }
        return holds
    }

    /// What holds back this job because the app was left.
    private func awayHolds(on id: WorkJobID) -> [WorkWait] {
        guard !isActive else { return [] }
        let isStoppedByPower = isLowPower && !allowsLowPower
        if !isStoppedByPower, let run, run.isGranted, mayGoOn(id, in: run) { return [] }
        return (isStoppedByPower ? [.lowPower] : []) + (stopped[id].map { [$0] } ?? []) + [.leftApp]
    }

    private func holds(on entry: WorkEntry) -> [WorkWait] { commonHolds + ownHolds(on: entry) + awayHolds(on: entry.id) }

    /// What holds back this job, in the order of `WorkWait`.
    private func ownHolds(on entry: WorkEntry) -> [WorkWait] {
        var holds: [WorkWait] = []
        if entry.isPaused || locked.contains(entry.id) { holds.append(.paused) }
        if let needed = need(of: entry) { holds.append(.needs(needed)) }
        switch readiness[entry.id] {
        case .ready?: break
        case .checking?, .saved?, .notWanted?, nil: holds.append(.checkingModel)
        case .missing(let model)?: holds.append(.needsModel(model))
        }
        return holds
    }

    /// The earlier kind of the same recording that comes first, wherever it stands. One that cannot
    /// go on holds back nobody who can do with the transcript that is there. Speakers cannot: the
    /// library puts no labels on a transcript that is about to be replaced.
    private func need(of entry: WorkEntry) -> WorkKind? {
        for earlier in WorkKind.allCases where earlier.rawValue < entry.kind.rawValue {
            let isHeld = entries.values.contains { other in
                guard other.kind == earlier, other.recordingID == entry.recordingID, other.failure == nil else { return false }
                if readiness[other.id] == .saved { return false }
                if earlier == .transcription, transcripts[entry.recordingID] != true || entry.kind == .speakers { return true }
                // They wait for a transcription that does not hold back this one.
                if earlier == .speakers, need(of: other) != nil { return false }
                if case .missing? = readiness[other.id] { return false }
                return !other.isPaused && !locked.contains(other.id)
            }
            if isHeld { return earlier }
        }
        return nil
    }

    private var runnable: [WorkEntry] { runnable(in: inOrder) }

    private func runnable(in order: @autoclosure () -> [WorkEntry]) -> [WorkEntry] {
        guard isRead, !transcriptionsAreUnreadable, commonHolds.isEmpty else { return [] }
        return order().filter { ownHolds(on: $0).isEmpty && awayHolds(on: $0.id).isEmpty }
    }

    /// Where the piece of a running job must not be finished.
    private static func interruption(of kind: WorkKind, by holds: [WorkWait]) -> WorkInterruption? {
        for hold in holds {
            switch (hold, kind) {
            case (.recording, .speakers), (.recording, .summary): return .recording
            case (.tooHot, .speakers): return .tooHot
            case (.leftApp, .speakers), (.leftApp, .summary): return .leftApp
            case (.paused, .speakers): return .paused
            default: continue
            }
        }
        return nil
    }

    // MARK: - Every change

    /// Every change comes through here. When it returns, the gate knows the new list, and a step
    /// that must not be finished has been told.
    private func changed() async {
        dropWhatIsOver()
        if isRead, !hasUnfinished { allowsLowPower = false }
        lookAtHeat()
        lookAtRun()
        wake()
        await publish()
        if let job = running, job.state != .saving {
            // Of one that is gone its service heard already.
            let reason = Self.interruption(of: job.kind, by: entries[job.id].map(holds(on:)) ?? commonHolds)
            // Told once for each time and each reason: a step may go on after one and not after the
            // next. Told again after a pause that was over before the step noticed.
            running?.interruption = reason
            if let reason, reason != job.interruption { await performers[job.kind]?.interrupt(job.id, for: reason) }
        }
        completeEndedRuns()
        if let run { run.report(activity(of: run)) }
        let snapshot = makeSnapshot()
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        changes.send(snapshot)
    }

    /// Jobs that end without a turn: their result is saved already, or nobody wants them any more.
    private func dropWhatIsOver() {
        for entry in inOrder where entry.kind != .transcription && running?.id != entry.id {
            switch readiness[entry.id] {
            case .saved?: end(entry.id, .done)
            case .notWanted?: forget(entry.id)
            // Its turn would have come, and its model is not there. Nobody asked for it.
            case .missing? where entry.origin == .automatic && holds(on: entry).count == 1: forget(entry.id)
            default: break
            }
        }
    }

    /// Tells the gate. Calls that come together end with the newest list: two messages to the
    /// gate could overtake each other.
    private func publish() async {
        wantedList += 1
        if isPublishing { return await withCheckedContinuation { publishWaiters.append($0) } }
        isPublishing = true
        while publishedList != wantedList {
            let number = wantedList
            await gate.arrange(mayPrepare ? [preparation] : runnable.map(\.id))
            publishedList = number
        }
        isPublishing = false
        let waiters = publishWaiters
        publishWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func listenForHeat() {
        guard heatListener == nil else { return }
        // The system says when the heat changes, but only to who has read it before.
        _ = isTooHot()
        heatListener = HeatListener(heatNotices) { [weak self] in Task { await self?.changed() } }
    }

    private func lookAtHeat() {
        isHot = isTooHot()
        // While it is hot it is looked at too: work must not wait for ever for a word that does not come.
        guard heatWatch == nil, hasUnfinished, isHot else { return }
        heatWatch = Task { [weak self, sleep] in
            let slept = (try? await sleep(Self.coolingPause)) != nil
            await self?.heatPauseEnded(looksAgain: slept)
        }
    }

    private func heatPauseEnded(looksAgain: Bool) async {
        heatWatch = nil
        if looksAgain { await changed() }
    }

    // MARK: - The pump

    private func wake() {
        hasChanged = true
        // Its place in line is worth nothing any more. The next first job needs a turn of its own.
        if let acquiring, acquiring.id != runnable.first?.id { acquiring.task.cancel() }
        guard pump == nil else { return }
        pump = Task(priority: .utility) { await self.runPump() }
    }

    /// One turn after the other. Only here is the gate taken and given back.
    private func runPump() async {
        while true {
            hasChanged = false
            await publish()
            let first = runnable.first
            if let holder = kept, holder.kind != first?.kind {
                // A quick look at another app does not cost a new load.
                if first == nil, !isShortOfMemory, isOnlyAway, !awayTooLong { startAwayPause() } else {
                    await free(holder)
                    continue
                }
            }
            guard let first, let performer = performers[first.kind] else {
                if hasChanged { continue }
                if mayPrepare, kept == nil, let lease = await gate.tryAcquire(owner: "\(WorkKind.transcription)", for: preparation) {
                    await prepareModel(lease)
                    continue
                }
                if hasChanged { continue }
                pump = nil
                return
            }
            guard let lease = await lease(for: first) else { continue }
            guard runnable.first?.id == first.id, let ticket = entries[first.id]?.ticket else {
                // With a model in memory the gate stays taken: the next round frees both.
                if kept == nil { await gate.release(lease) }
                continue
            }
            running = Running(id: first.id, kind: first.kind, lease: lease, hasModel: kept != nil, wasOffScreen: !isActive)
            kept = nil
            await changed()
            let turn = await performer.perform(ticket, lease)
            await settle(turn, of: first.id)
        }
    }

    /// A turn with no job. The model is let go at once after it, unless a transcription waits by then.
    private func prepareModel(_ lease: HeavyWorkGate.Lease) async {
        guard let transcription = performers[.transcription] else { return await gate.release(lease) }
        running = Running(id: preparation, kind: .transcription, lease: lease, hasModel: true, wasOffScreen: !isActive)
        await changed()
        let turn = await transcription.prepareModel(lease)
        // It gave way before it began.
        if case .gaveWay = turn.end {} else { hasModelToPrepare = false }
        await settle(turn, of: preparation)
    }

    /// The kept model's lease for this job, or a new one. `nil`: something changed meanwhile.
    private func lease(for entry: WorkEntry) async -> HeavyWorkGate.Lease? {
        if let holder = kept {
            guard let lease = await gate.pass(holder.lease, to: entry.id) else { return nil }
            kept?.lease = lease
            return lease
        }
        let owner = "\(entry.kind)"
        let task = Task { [gate] in try? await gate.acquire(owner: owner, for: entry.id) }
        acquiring = (entry.id, task)
        // It can have changed while this came here.
        if runnable.first?.id != entry.id { task.cancel() }
        let lease = await task.value
        acquiring = nil
        return lease
    }

    private func settle(_ turn: WorkTurn, of id: WorkJobID) async {
        guard let job = running else { return }
        // The end first, while it still counts as running: nothing else can begin meanwhile.
        switch turn.end {
        case .done:
            end(id, .done)
        case .failed(let failure):
            fail(id, failure)
        case .notReady(let answer):
            resetStarts(id)
            // Without an answer until the new one is there. With the one it began with it would run again
            // at once, and again without end when each turn makes its answer old.
            readiness[id] = job.readinessIsOld ? nil : answer
            if job.readinessIsOld { ask(id) }
        case .gaveWay(let losesProgress):
            resetStarts(id)
            if job.readinessIsOld, entries[id] != nil { ask(id) }
            if losesProgress, var entry = entries[id], entry.failure == nil, !entry.isPaused {
                // Short visits must not hold up the other recordings with work that begins anew.
                entry.position = end
                try? save(entry)
            }
        }
        running = nil
        switch turn.model {
        case .closed: await release(job.lease)
        case .loaded: kept = Kept(kind: job.kind, lease: job.lease)
        case .stuck: await leave(job.lease)
        }
        // A prepared model is kept for a transcription that came meanwhile, and for nothing else.
        let isWanted = id != preparation || entries.values.contains { $0.failure == nil && $0.kind == .transcription }
        if isShortOfMemory || !isWanted, let holder = kept { await free(holder) }
        await changed()
    }

    private func free(_ holder: Kept) async {
        let isFreed = await performers[holder.kind]?.letGo(holder.lease) != false
        // Not before: a warning can come while the model leaves.
        kept = nil
        completeEndedRuns()
        if isFreed { await release(holder.lease) } else { await leave(holder.lease) }
    }

    /// Every model that is gone comes through here. After a warning the gate rests before the next
    /// one loads, whatever its kind.
    private func release(_ lease: HeavyWorkGate.Lease) async {
        guard isShortOfMemory else { return await gate.release(lease) }
        await changed()
        await gate.release(lease, resting: Self.memoryRest)
        isShortOfMemory = false
        await changed()
    }

    /// Nothing but the app's being away holds back the work.
    private var isOnlyAway: Bool { !isActive && !transcriptionsAreUnreadable && commonHolds.isEmpty && endedRuns.isEmpty }

    private func startAwayPause() {
        guard awayPause == nil else { return }
        awayPause = Task { [weak self, sleep] in
            guard (try? await sleep(Self.awayModelRetention)) != nil else { return }
            await self?.wasAwayTooLong()
        }
    }

    private func wasAwayTooLong() {
        guard !isActive else { return }
        awayTooLong = true
        wake()
    }

    /// The gate stays taken until the call that does not come back is over.
    private func leave(_ lease: HeavyWorkGate.Lease) async {
        if stuckEndedEarly.remove(lease) != nil { return await release(lease) }
        stuck[lease] = isShortOfMemory
        isShortOfMemory = false
    }

    // MARK: - After the app is left

    /// What the person does on screen, and nothing else, can begin a run or add to it.
    private func personActed(on id: WorkJobID) {
        guard mayWorkAway, scheduler != nil, isActive, let entry = entries[id], entry.failure == nil else { return }
        candidates[id] = .personActed
    }

    /// Whether the job belongs to the run and has an engine that may work off screen.
    private func mayGoOn(_ id: WorkJobID, in run: BackgroundRun) -> Bool {
        guard run.unfinished.contains(id), stopped[id] == nil, !failedOffScreen.contains(id), let engine = engines[id], let scheduler,
              case .runs(let needsGraphics) = rules.answer(for: engine, offersGraphics: scheduler.offersGraphics) else { return false }
        return !needsGraphics || run.hasGraphics
    }

    /// Whether anything can still come of the job in this run without the person.
    private func canGoOn(_ id: WorkJobID, in run: BackgroundRun) -> Bool {
        guard let entry = entries[id], entry.failure == nil, !entry.isPaused, !locked.contains(id) else { return false }
        // A call that does not come back has the device.
        if !isActive { guard mayGoOn(id, in: run), running != nil || stuck.isEmpty else { return false } }
        if running?.id == id { return true }
        switch readiness[id] {
        case .missing?, .saved?, .notWanted?: return false
        case .ready?, .checking?, nil: break
        }
        guard let needed = need(of: entry), let earlier = job(needed, for: entry.recordingID, failed: false) else { return true }
        return canGoOn(earlier, in: run)
    }

    /// Whether the job goes on after leaving, as far as anybody can know: the same as for the work off
    /// screen, for it and for everything that it still waits for.
    private func isPromised(_ id: WorkJobID, in run: BackgroundRun) -> Bool {
        guard run.isGranted, canGoOn(id, in: run), let entry = entries[id], running?.id == id || readiness[id] == .ready,
              mayGoOn(id, in: run), running != nil || stuck.isEmpty else { return false }
        // Speakers that begin by themselves after the transcription come before a summary.
        if entry.kind == .summary, need(of: entry) == .transcription, job(.speakers, for: entry.recordingID, failed: false) == nil {
            switch following {
            case .nothing: break
            case .unknown: return false
            case .engine(let engine):
                guard let scheduler, case .runs(let needsGraphics) = rules.answer(for: engine, offersGraphics: scheduler.offersGraphics),
                      !needsGraphics || run.hasGraphics else { return false }
            }
        }
        return whatHolds(entry).allSatisfy { isPromised($0, in: run) }
    }

    /// The earlier jobs of the same recording that have to end before this one can begin.
    private func whatHolds(_ entry: WorkEntry) -> [WorkJobID] {
        guard let first = need(of: entry) else { return [] }
        return entries.values.filter { other in
            guard other.recordingID == entry.recordingID, other.failure == nil, first.rawValue <= other.kind.rawValue,
                  other.kind.rawValue < entry.kind.rawValue else { return false }
            if other.kind == first { return true }
            // Its turn comes after the first one, unless it cannot have one.
            if case .missing? = readiness[other.id] { return false }
            return readiness[other.id] != .saved && !other.isPaused && !locked.contains(other.id)
        }.map(\.id)
    }

    /// Begins a run, adds to it, or ends it. Every reason for an end is here, but for the one that
    /// comes from the system.
    private func lookAtRun() {
        // First, from its first moment on. Its own activity stays alone, and nothing begins beside it.
        guard !isRecording, !gate.recording.isOn else { return endRun(nil) }
        // Also on screen: the system would end a task in which nothing moves.
        guard !isHot else { return endRun(.tooHot) }
        takeCandidates()
        guard let run else { return }
        if !isActive, isLowPower, !allowsLowPower { return endRun(.lowPower) }
        if candidates.isEmpty, !run.unfinished.contains(where: { canGoOn($0, in: run) }) { endRun(nil) }
    }

    private func takeCandidates() {
        guard let scheduler else { return }
        var new: [WorkJobID] = [], needsGraphics = false
        for id in Array(candidates.keys) {
            guard let answer = readiness[id] else { continue }
            candidates[id] = nil
            guard answer == .ready || answer == .checking, !failedOffScreen.contains(id), let engine = engines[id],
                  case .runs(let needs) = rules.answer(for: engine, offersGraphics: scheduler.offersGraphics) else { continue }
            // Off screen no other task can be asked for.
            if needs, run?.hasGraphics != true { if isActive { needsGraphics = true } else { continue } }
            new.append(id)
        }
        guard !new.isEmpty else { return }
        if run == nil || needsGraphics {
            guard isActive else { return }
            new = (run?.unfinished ?? []) + new
            let next = BackgroundRun(hasGraphics: needsGraphics)
            // It takes the place of the one before, with all that belongs to that.
            if let run { for (id, reason) in candidates where reason == .follows(run.id) { candidates[id] = .follows(next.id) } }
            endRun(nil)
            run = next
        }
        guard let run else { return }
        for id in new {
            run.join(id)
            if let fraction = fractions[id] { run.moved(id, to: fraction) }
        }
        if !run.isAskedFor { ask(scheduler, for: run) }
    }

    private func ask(_ scheduler: any RunScheduler, for run: BackgroundRun) {
        run.isAskedFor = true
        guard let activity = activity(of: run) else { return }
        Task { [weak self, id = run.id, needsGraphics = run.hasGraphics] in
            // It can have been left or be over by now.
            guard await self?.isWanted(id) == true else { return }
            let isTaken = await scheduler.submit(id, activity, needsGraphics: needsGraphics, granted: { [weak self] task in
                Task { [weak self] in if let self { await self.granted(task, for: id) } else { task.complete(success: false) } }
            }, expired: { [weak self] in
                Task { [weak self] in await self?.expired(id) }
            })
            if !isTaken { await self?.refused(id) }
        }
    }

    private func isWanted(_ id: UUID) async -> Bool {
        guard run?.id == id else { return false }
        if !isActive { await refused(id) }
        return isActive
    }

    /// Everything pauses when the app is left, as without a system that allows it.
    private func refused(_ id: UUID) async {
        guard let run, run.id == id else { return }
        drop(run)
        await changed()
    }

    private func granted(_ task: any RunTask, for id: UUID) async {
        // It came too late, and starts nothing.
        guard let run, run.id == id, !run.isGranted else { return task.complete(success: false) }
        run.begin(task)
        await changed()
    }

    /// By the system or by the person in the system's activity: it does not say which. So it is a pause.
    private func expired(_ id: UUID) async {
        // It can come before the word that the task has begun.
        guard run?.id == id else { return }
        endRun(.endedBySystem)
        await changed()
    }

    /// The one end of a run. From here on nothing of it may work off screen.
    /// - Parameter reason: What its jobs say until the app is opened again, if they cannot go on.
    private func endRun(_ reason: WorkWait?) {
        guard let run else { return }
        if !isActive, let reason {
            for id in run.unfinished where stopped[id] == nil { stopped[id] = reason }
            if reason == .lowPower { stoppedByLowPower = Set(run.unfinished) }
        }
        run.report(nil)
        drop(run)
        guard run.isGranted else {
            scheduler?.withdraw(run.id)
            return
        }
        // Settled now: what comes later changes nothing about the model that has to go.
        run.mustClose = !isActive || !commonHolds.isEmpty
        endedRuns.append(run)
        Task { [weak self, sleep, id = run.id] in
            try? await sleep(Self.closingTime)
            await self?.closingTimeIsOver(for: id)
        }
        completeEndedRuns()
    }

    private func drop(_ run: BackgroundRun) {
        self.run = nil
        candidates = candidates.filter { $0.value != .follows(run.id) }
    }

    /// The model is gone, or none has to go.
    private func completeEndedRuns() {
        guard !endedRuns.isEmpty else { return }
        let isClosed = running == nil && kept == nil && stuck.isEmpty
        for run in endedRuns where isClosed || !run.mustClose { run.complete() }
        endedRuns.removeAll(where: \.isCompleted)
    }

    private func closingTimeIsOver(for id: UUID) {
        endedRuns.first { $0.id == id }?.complete()
        endedRuns.removeAll { $0.id == id }
    }

    /// `nil`: what is shown stays.
    private func activity(of run: BackgroundRun) -> RunActivity? {
        if let running, run.unfinished.contains(running.id) {
            let stage: RunActivity.Stage = switch running.state {
            case .running: .working
            case .saving: .saving
            case .preparing, .waiting, .failed: .loading
            }
            return RunActivity(kind: running.kind, stage: stage, number: run.number, count: run.count)
        }
        guard let next = inOrder.first(where: { run.unfinished.contains($0.id) }) else { return nil }
        return RunActivity(kind: next.kind, stage: .waiting, number: run.number, count: run.count)
    }

    // MARK: - What is shown

    /// - Parameter first: the first that may run. It takes a look at the whole list, so whoever asks for
    ///   many jobs finds it once.
    private func state(of entry: WorkEntry, first: @autoclosure () -> WorkJobID?) -> WorkState {
        if let failure = entry.failure { return .failed(failure) }
        if let running, running.id == entry.id { return running.state }
        if readiness[entry.id] == .saved { return .saving }
        // It is the model of this job that is being loaded.
        if running?.id == preparation, engines[entry.id] == .parakeet, first() == entry.id { return .preparing }
        return .waiting(holds(on: entry).min { Self.rank($0) < Self.rank($1) } ?? .turn)
    }

    private static func rank(_ wait: WorkWait) -> Int {
        switch wait {
        case .recording: 0
        case .tooHot: 1
        case .lowMemory: 2
        case .paused: 3
        case .needs: 4
        case .checkingModel: 5
        case .needsModel: 6
        case .lowPower: 7
        case .endedBySystem: 8
        case .leftApp: 9
        case .turn: 10
        }
    }

    private func shown(_ entry: WorkEntry, state: WorkState, isNext: Bool = false) -> WorkJob {
        let isRunning = running?.id == entry.id, isFinal = entry.failure != nil || state == .saving
        return WorkJob(
            id: entry.id, recordingID: entry.recordingID, kind: entry.kind, origin: entry.origin, state: state, isNext: isNext,
            isPausing: isRunning && entry.isPaused && !isFinal,
            canPause: !entry.isPaused && !isFinal && !locked.contains(entry.id),
            canDoNext: !isRunning && !isNext && !entry.isPaused && !isFinal && !locked.contains(entry.id) && need(of: entry) == nil,
            pauseLosesProgress: isRunning && entry.kind == .speakers && !isFinal,
            savedFraction: fractions[entry.id],
            runsAfterLeaving: run.map { isPromised(entry.id, in: $0) } ?? false
        )
    }

    private func makeSnapshot() -> WorkSnapshot {
        let order = inOrder
        let next = next(in: order)
        let first = running?.id == preparation ? runnable(in: order).first?.id : nil
        let jobs = order.filter { $0.id == running?.id } + order.filter { $0.id != running?.id }
            + entries.values.filter { $0.failure != nil }.sorted(by: WorkEntry.inOrder)
        var snapshot = WorkSnapshot(
            jobs: jobs.map { shown($0, state: state(of: $0, first: first), isNext: $0.id == next) }, isLowPower: isLowPower, allowsLowPower: allowsLowPower,
            isUnreadable: couldNotBeRead || transcriptionsAreUnreadable, hasSetAside: hasSetAside
        )
        snapshot.isPreparingModel = running?.id == preparation
        return snapshot
    }
}

/// Says every change of the heat, for as long as somebody has it.
private final class HeatListener {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    init(_ center: NotificationCenter, changed: @escaping @Sendable () -> Void) {
        self.center = center
        token = center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in changed() }
    }

    deinit { center.removeObserver(token) }
}
