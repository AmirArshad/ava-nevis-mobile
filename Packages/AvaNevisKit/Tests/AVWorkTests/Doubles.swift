import AVCore
import Foundation
import Testing
@testable import AVWork

/// What is on the disk of one simulated installation, and all that survives the end of the app.
struct DiskState: Sendable {
    struct Transcription: Sendable {
        var recording: RecordingID
        var sequence: Int
        var pieces = 0
    }

    var recordings: Set<RecordingID> = []
    /// The `job.json` files.
    var transcriptions: [WorkJobID: Transcription] = [:]
    /// Finished pieces of summaries.
    var pieces: [WorkJobID: Int] = [:]
    /// Every result that was ever saved, in order. The same twice: a job ran twice.
    var saved: [Saved] = []

    struct Saved: Hashable, Sendable {
        var kind: WorkKind
        var recording: RecordingID
        var job: WorkJobID
    }

    func results(_ kind: WorkKind, of id: RecordingID) -> [Saved] { saved.filter { $0.kind == kind && $0.recording == id } }
}

final class Installation: @unchecked Sendable {
    static let modelID = ModelID(rawValue: "model")

    let root: URL
    let gate: HeavyWorkGate
    let meter = ModelMeter()
    let clock = HandClock()
    /// Where the queue hears of the heat. Each installation has its own.
    let heatNotices = NotificationCenter()
    /// The gate's own, for the rest after a warning.
    let rest = HandClock()
    private let lock = NSRecursiveLock()
    private var disk: DiskState
    private var kills: [(state: DiskState, files: [String: Data])]?
    private var full = false, hot = false
    private var sequence = 0

    init(_ disk: DiskState = DiskState(), files: [String: Data] = [:]) throws {
        gate = HeavyWorkGate { [rest] in try await rest.sleep($0) }
        self.disk = disk
        sequence = disk.transcriptions.values.map(\.sequence).max() ?? 0
        root = FileManager.default.temporaryDirectory.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, data) in files { try data.write(to: root.appendingPathComponent(name)) }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func locked<Value>(_ body: () throws -> Value) rethrows -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var state: DiskState { locked { disk } }
    /// The disk takes no new file any more. Removing works.
    var isFull: Bool { get { locked { full } } set { locked { full = newValue } } }
    /// A change is told, as the system tells it.
    var isHot: Bool {
        get { locked { hot } }
        set {
            locked { hot = newValue }
            heatNotices.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        }
    }
    /// It is cool again, and the word of it does not come.
    func coolsUnnoticed() { locked { hot = false } }

    @discardableResult
    func change<Value>(_ body: (inout DiskState) -> Value) -> Value {
        locked {
            defer { noteKill() }
            return body(&disk)
        }
    }

    func add(_ recordings: RecordingID...) { change { $0.recordings.formUnion(recordings) } }

    /// As `TranscriptionQueue.enqueue`: the job file first.
    func newTranscription(of id: RecordingID) -> SavedTranscription {
        locked {
            sequence += 1
            let job = WorkJobID()
            return change {
                for (old, value) in $0.transcriptions where value.recording == id { $0.transcriptions[old] = nil }
                $0.transcriptions[job] = .init(recording: id, sequence: sequence)
                return SavedTranscription(id: job, recordingID: id, sequence: sequence)
            }
        }
    }

    /// From here on what a kill would leave is kept after every change.
    func recordKills() { locked { kills = [] } }
    var recordedKills: [(state: DiskState, files: [String: Data])] { locked { kills ?? [] } }

    private func noteKill() { if kills != nil { kills?.append((disk, files)) } }

    var files: [String: Data] {
        locked {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".json") }
            return Dictionary(uniqueKeysWithValues: names.compactMap { name in
                (try? Data(contentsOf: root.appendingPathComponent(name))).map { (name, $0) }
            })
        }
    }

    func json(_ id: WorkJobID) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent("\(id.rawValue.uuidString).json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    var store: WorkStore {
        WorkStore(
            root: root,
            writeFile: { [unowned self] data, url in
                try locked {
                    if full { throw POSIXError(.ENOSPC) }
                    // Renamed, not forced to disk: thousands of these.
                    try data.write(to: url, options: .atomic)
                    noteKill()
                }
            },
            removeFile: { [unowned self] url in
                locked {
                    unlink(url.path)
                    noteKill()
                }
            }
        )
    }
}

/// Every model in memory, whoever loaded it.
final class ModelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: [WorkKind] = []
    private var most = 0
    private var log: [String] = []

    var highest: Int { lock.withLock { most } }
    var isEmpty: Bool { lock.withLock { loaded.isEmpty } }
    var events: [String] { lock.withLock { log } }
    func note(_ event: String) { lock.withLock { log.append(event) } }

    func open(_ kind: WorkKind) {
        lock.withLock {
            loaded.append(kind)
            most = max(most, loaded.count)
            log.append("load \(kind)")
        }
    }

    func close(_ kind: WorkKind) {
        lock.withLock {
            loaded.firstIndex(of: kind).map { _ = loaded.remove(at: $0) }
            log.append("close \(kind)")
        }
    }
}

/// Time that stands still until a test moves it.
final class HandClock: @unchecked Sendable {
    private let lock = NSLock()
    private var sleeping: [UUID: Duration] = [:]
    var sleepers: [Duration] { lock.withLock { Array(sleeping.values) } }
    /// Ends every sleep that goes on now.
    func pass() { lock.withLock { sleeping = [:] } }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        lock.withLock { sleeping[id] = duration }
        defer { lock.withLock { sleeping[id] = nil } }
        while lock.withLock({ sleeping[id] != nil }) { try await Task.sleep(for: .microseconds(300)) }
    }
}

/// A service of one kind that does nothing but keep to the rules of `WorkPerformer`.
actor ScriptedPerformer: WorkPerformer {
    nonisolated let kind: WorkKind
    private let world: Installation
    private unowned let desk: WorkQueue
    private let count: Int
    private var hasModel = false
    private var interrupted: Set<WorkJobID> = []
    private(set) var interruptions: [WorkInterruption] = []
    private(set) var performed: [WorkJobID] = []
    private var savingNow: WorkJobID?
    /// The transcript is there, and the speakers' job could not be written.
    private var unannounced: Set<WorkJobID> = []
    private var stuckLease: HeavyWorkGate.Lease?

    /// The piece does not come to its end until let go.
    var isHeld = false
    var holdsLoading = false
    /// Goes on after an interruption, as Apple's model does when the app is left.
    var isDeaf = false
    /// A piece fails, and its call does not come back.
    var hangs = false
    var failure: WorkFailure?
    var answer = WorkReadiness.ready
    /// The question about a job has no answer until let go.
    var holdsAnswer = false
    var isUnprepared = false
    var isWanted = false
    var cannotRead = false
    var refusesDiscard = false
    /// What it says that it works with, and what it loads in the end if that is another one.
    var uses: WorkEngine?
    var loads: WorkEngine?

    init(_ kind: WorkKind, _ world: Installation, _ desk: WorkQueue) {
        self.kind = kind
        self.world = world
        self.desk = desk
        count = kind == .speakers ? 1 : 3
        uses = switch kind { case .transcription: .parakeet; case .speakers: .communityOne; case .summary: .appleSummary }
    }

    func set(_ change: @Sendable (isolated ScriptedPerformer) -> Void) { change(self) }

    /// A model was set up, checked or removed.
    func become(_ answer: WorkReadiness) async {
        self.answer = answer
        await desk.readinessChanged(kind)
    }

    func readiness(of job: WorkTicket) async -> WorkReadiness {
        while holdsAnswer { try? await Task.sleep(for: .microseconds(300)) }
        // Saved, and the app ended before the order file went.
        if kind != .transcription, world.state.saved.contains(where: { $0.job == job.id }) { return .saved }
        if job.origin == .automatic, kind == .speakers, !isWanted { return .notWanted }
        if unannounced.contains(job.id) {
            // It looks at the files, and that takes a moment.
            try? await Task.sleep(for: .milliseconds(5))
            return .saved
        }
        return answer
    }

    func engine(of job: WorkTicket) -> WorkEngine? { uses }

    func isWantedUnasked(for id: RecordingID) -> Bool { isWanted && world.state.results(.speakers, of: id).count < world.state.results(.transcription, of: id).count }

    func followsUnasked() -> WorkFollowing { isWanted ? uses.map(WorkFollowing.engine) ?? .unknown : .nothing }

    func savedJobs() -> [SavedTranscription]? {
        cannotRead ? nil : world.state.transcriptions.map { SavedTranscription(id: $0, recordingID: $1.recording, sequence: $1.sequence) }
    }

    func interrupt(_ id: WorkJobID, for reason: WorkInterruption) {
        if !isDeaf { interrupted.insert(id) }
        interruptions.append(reason)
    }

    func hasModelToPrepare() -> Bool { isUnprepared }

    func prepareModel(_ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        guard await world.gate.mayGoOn(lease) else { return gaveWay() }
        isUnprepared = false
        hasModel = true
        world.meter.open(kind)
        for _ in 0..<20 { await Task.yield() }
        while holdsLoading { try? await Task.sleep(for: .microseconds(300)) }
        guard hangs else { return WorkTurn(.done, model: .loaded) }
        (stuckLease, hasModel) = (lease, false)
        return WorkTurn(.done, model: .stuck)
    }

    func letGo(_ lease: HeavyWorkGate.Lease) -> Bool {
        closeModel()
        return true
    }

    private func closeModel() {
        if hasModel { world.meter.close(kind) }
        hasModel = false
    }

    func discard(_ job: WorkTicket) async -> Bool {
        interrupted.insert(job.id)
        guard kind == .transcription else {
            world.change { $0.pieces[job.id] = nil }
            return true
        }
        guard savingNow != job.id, !refusesDiscard else { return false }
        world.change { $0.transcriptions[job.id] = nil }
        await desk.transcriptionEnded(job.id, world.state.recordings.contains(job.recordingID) ? .cancelled : nil)
        return true
    }

    func askAgain(_ job: WorkTicket) async -> Bool {
        guard world.state.recordings.contains(job.recordingID) else { return false }
        await desk.transcriptionJoined(world.newTranscription(of: job.recordingID))
        return true
    }

    private func pieces(_ id: WorkJobID) -> Int {
        kind == .transcription ? world.state.transcriptions[id]?.pieces ?? 0 : world.state.pieces[id] ?? 0
    }

    private func gaveWay(losesProgress: Bool = false) -> WorkTurn {
        // Only transcription leaves its model open, for its next job.
        if kind != .transcription { closeModel() }
        return WorkTurn(.gaveWay(losesProgress: losesProgress), model: hasModel ? .loaded : .closed)
    }

    func perform(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        interrupted.remove(job.id)
        performed.append(job.id)
        await Task.yield()
        if kind != .transcription, world.state.results(.transcription, of: job.recordingID).isEmpty {
            return WorkTurn(.failed(WorkFailure(code: "NO_TRANSCRIPT", remedy: .none)))
        }
        guard await world.gate.mayGoOn(lease) else { return gaveWay() }
        if !hasModel {
            guard await desk.willLoad(job.id, with: loads ?? uses) else { return gaveWay() }
            guard await world.gate.mayGoOn(lease) else { return gaveWay() }
            hasModel = true
            world.meter.open(kind)
            while holdsLoading, !interrupted.contains(job.id) { try? await Task.sleep(for: .microseconds(300)) }
        }
        while pieces(job.id) < count {
            guard !interrupted.contains(job.id), await world.gate.mayGoOn(lease) else { return gaveWay() }
            let number = pieces(job.id)
            world.meter.note("\(kind) \(job.recordingID) \(number)")
            await desk.isRunning(job.id, fraction: Double(number) / Double(count))
            for _ in 0..<3 { await Task.yield() }
            while isHeld, !interrupted.contains(job.id) { try? await Task.sleep(for: .microseconds(300)) }
            if hangs {
                stuckLease = lease
                hasModel = false
                if kind == .transcription { await end(job, failed: Self.hung) }
                return WorkTurn(.failed(Self.hung), model: .stuck)
            }
            if let failure {
                if await desk.isFailureOfLeaving(job.id) { return gaveWay() }
                // As the real one: the order hears of it before the library does.
                if kind == .transcription { await end(job, failed: failure) }
                closeModel()
                return WorkTurn(.failed(failure))
            }
            if interrupted.contains(job.id) { return gaveWay(losesProgress: kind == .speakers) }
            if kind == .speakers { break }
            world.change {
                if self.kind == .transcription { $0.transcriptions[job.id]?.pieces += 1 } else { $0.pieces[job.id, default: 0] += 1 }
            }
            await desk.savedPiece(of: job.id, fraction: Double(number + 1) / Double(count))
        }
        guard await desk.willSave(job.id) else { return gaveWay() }
        savingNow = job.id
        defer { savingNow = nil }
        await Task.yield()
        guard world.state.recordings.contains(job.recordingID) else {
            if kind == .transcription { await end(job, nil) }
            return gaveWay()
        }
        world.change {
            // The name of the saved file carries the job's id: the same twice is one.
            let result = DiskState.Saved(kind: self.kind, recording: job.recordingID, job: job.id)
            if self.kind != .transcription || !$0.saved.contains(result) { $0.saved.append(result) }
            $0.pieces[job.id] = nil
        }
        if kind != .transcription { closeModel() }
        if kind == .transcription {
            guard await desk.transcriptWasSaved(for: job.recordingID) else {
                unannounced.insert(job.id)
                await desk.readinessChanged(kind)
                return WorkTurn(.notReady(.saved), model: .loaded)
            }
            await end(job, .done)
        }
        return WorkTurn(.done, model: hasModel ? .loaded : .closed)
    }

    /// As at the next piece of work and at launch.
    func finishSaved(_ job: SavedTranscription) async {
        guard await desk.transcriptWasSaved(for: job.recordingID) else { return }
        world.change { $0.transcriptions[job.id] = nil }
        await desk.transcriptionEnded(job.id, .done)
    }

    private static let hung = WorkFailure(code: "HUNG", remedy: .retry)

    private func end(_ job: WorkTicket, failed: WorkFailure) async {
        await desk.transcriptionEnded(job.id, .failed(failed))
        world.change { $0.transcriptions[job.id] = nil }
    }

    private func end(_ job: WorkTicket, _ result: WorkEnding.Result?) async {
        world.change { $0.transcriptions[job.id] = nil }
        await desk.transcriptionEnded(job.id, result)
    }

    /// The call that hung comes back.
    func endHang() async {
        hangs = false
        guard let lease = stuckLease else { return }
        stuckLease = nil
        world.meter.close(kind)
        await desk.stuckCallEnded(lease)
    }
}

/// One start of the app.
struct Launch: Sendable {
    let world: Installation
    let queue: WorkQueue
    let transcription, speakers, summary: ScriptedPerformer

    var performers: [ScriptedPerformer] { [transcription, speakers, summary] }

    init(_ world: Installation, active: Bool = true, starts: Bool = true, wantsSpeakers: Bool = false, scheduler: FakeScheduler? = nil, rules: OffScreenRules = OffScreenRules()) async {
        self.world = world
        queue = WorkQueue(
            gate: world.gate, store: world.store, scheduler: scheduler, rules: rules,
            recording: { [unowned world] id in
                let state = world.state
                if !state.recordings.contains(id) { return .gone }
                return state.results(.transcription, of: id).isEmpty ? .withoutTranscript : .withTranscript
            },
            isTooHot: { [unowned world] in world.isHot },
            heatNotices: world.heatNotices,
            sleep: { [clock = world.clock] in try await clock.sleep($0) },
            now: { Date(timeIntervalSince1970: 1_800_000_000.75) }
        )
        transcription = ScriptedPerformer(.transcription, world, queue)
        speakers = ScriptedPerformer(.speakers, world, queue)
        summary = ScriptedPerformer(.summary, world, queue)
        await speakers.set { $0.isWanted = wantsSpeakers }
        for performer in performers { await queue.connect(performer, for: performer.kind) }
        await queue.setAppActive(active)
        if starts { await queue.start() }
    }

    @discardableResult
    func transcribe(_ id: RecordingID) async -> WorkJobID {
        let job = world.newTranscription(of: id)
        await queue.transcriptionJoined(job)
        return job.id
    }

    /// As when the person asks for it: the service says so.
    func transcribeAsked(_ id: RecordingID) async -> WorkJobID {
        let job = await transcribe(id)
        await queue.wasAskedFor(job)
        return job
    }

    func waits(_ id: WorkJobID, _ wait: WorkWait) async throws {
        try await eventually("\(wait)") { await state(id) == .waiting(wait) }
    }

    func state(_ id: WorkJobID) async -> WorkState? { await job(id)?.state }
    func job(_ id: WorkJobID) async -> WorkJob? { await queue.snapshot().jobs.first { $0.id == id } }

    func runs(_ id: WorkJobID) async throws {
        try await eventually("it runs") { if case .running? = await state(id) { true } else { false } }
    }

    /// Nothing is left to do, and nobody holds the gate or a model.
    func isDone() async throws {
        // What is left stands in the message.
        // Every rest and pause is over at once.
        let time = Task { while !Task.isCancelled { world.clock.pass(); world.rest.pass(); try? await Task.sleep(for: .milliseconds(1)) } }
        defer { time.cancel() }
        try await eventually("everything is done", { "\(await queue.snapshot().jobs.map { "\($0.kind) \($0.recordingID) \($0.state)" }), gate: \(await world.gate.holder ?? "free")" }) {
            let snapshot = await queue.snapshot()
            let isFree = await world.gate.holder == nil
            return snapshot.jobs.allSatisfy { if case .failed = $0.state { true } else { false } } && isFree && world.meter.isEmpty
        }
    }
}

struct TimedOut: Error { var what: String }

func eventually(_ what: String, _ left: () async -> String = { "" }, _ condition: () async throws -> Bool) async throws {
    // Long, for a Mac that is busy, and shorter than the limit of a suite, so that this says what is missing.
    let deadline = ContinuousClock.now + .seconds(90)
    // Hundreds of tests wait at the same time. Each look costs the queue a list of all its jobs, and
    // looks without a pause took so much of a busy Mac that the work itself ran out of time.
    var pause = Duration.microseconds(500)
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: pause)
        pause = min(pause * 2, .milliseconds(16))
    }
    Issue.record("Never happened: \(what) \(await left())")
    throw TimedOut(what: what)
}
