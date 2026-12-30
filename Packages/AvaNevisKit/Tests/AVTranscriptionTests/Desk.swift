import AVCore
import Foundation
@testable import AVTranscription

/// Stands for the order of all model work, with transcriptions only and in the order they joined.
/// The real one is in a target that this one cannot see; `AVWorkTests` has both together.
actor Desk: WorkDesk {
    private let gate: HeavyWorkGate
    private let service: TranscriptionQueue
    private let sleep: @Sendable (Duration) async throws -> Void
    private let changes = Broadcaster<WorkSnapshot>()

    private var order: [SavedTranscription] = []
    private var readiness: [WorkJobID: WorkReadiness] = [:]
    private var questions: [WorkJobID: Int] = [:]
    private var isActive: Bool
    private var isRead = false, canBeRead = true
    private var isShortOfMemory = false, hasPiece = false
    private var running: WorkJobID?
    private var kept: HeavyWorkGate.Lease?
    private var stuck: Set<HeavyWorkGate.Lease> = [], endedEarly: Set<HeavyWorkGate.Lease> = []
    private var pump: Task<Void, Never>?
    private var retention: Task<Void, Never>?
    private var hasChanged = false

    /// The speakers' job cannot be written.
    private var refusesTranscripts = false
    private(set) var savedTranscripts: [RecordingID] = []
    private(set) var ended: [(id: WorkJobID, result: WorkEnding.Result?)] = []
    var names: [RecordingID] { order.map(\.recordingID) }
    var jobs: [SavedTranscription] { order }

    init(
        gate: HeavyWorkGate, service: TranscriptionQueue, isActive: Bool, sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        (self.gate, self.service, self.isActive, self.sleep) = (gate, service, isActive, sleep)
    }

    /// For a queue that `World` did not make. Whoever asks for it has to keep it.
    static func started(_ gate: HeavyWorkGate, _ service: TranscriptionQueue, isActive: Bool = true) async -> Desk {
        let desk = Desk(gate: gate, service: service, isActive: isActive) { try await Task.sleep(for: $0) }
        await service.follow(desk)
        await desk.start()
        return desk
    }

    /// Nothing is under way, and nothing starts before the next change.
    var isAtRest: Bool { pump == nil }

    @discardableResult
    func start() async -> Bool {
        if isRead { return true }
        guard let saved = await service.savedJobs() else { return false }
        if isRead { return true }
        isRead = true
        for job in saved where job.failure == nil { join(job) }
        await changed()
        return true
    }

    func setAppActive(_ active: Bool) async {
        isActive = active
        retention?.cancel()
        retention = nil
        if active { for job in order { ask(job) } }
        await changed()
        if active { await start() }
        await service.setAppActive(active)
    }

    func memoryWarning() async {
        guard running != nil || kept != nil else { return }
        isShortOfMemory = true
        await changed()
    }

    func setRefusesTranscripts(_ refuses: Bool) { refusesTranscripts = refuses }

    // MARK: What the service says

    func readinessChanged(_ kind: WorkKind) async {
        guard kind == .transcription else { return }
        for job in order { ask(job) }
    }
    func isRunning(_ id: WorkJobID, fraction: Double?) {}
    func savedPiece(of id: WorkJobID, fraction: Double?) async {
        hasPiece = true
        await changed()
    }
    func willLoad(_ id: WorkJobID, with engine: WorkEngine?) -> Bool {
        isShortOfMemory = false
        return true
    }
    func willSave(_ id: WorkJobID) -> Bool { true }
    func transcriptionsCanBeRead(_ canBeRead: Bool) async {
        self.canBeRead = canBeRead
        await changed()
        if canBeRead { Task { await start() } }
    }
    func stuckCallEnded(_ lease: HeavyWorkGate.Lease) async {
        if stuck.remove(lease) != nil { await gate.release(lease) } else { endedEarly.insert(lease) }
    }
    func transcriptionJoined(_ job: SavedTranscription) async {
        guard isRead else { return }
        join(job)
        await changed()
    }
    func transcriptWasSaved(for id: RecordingID) -> Bool {
        guard !refusesTranscripts else { return false }
        savedTranscripts.append(id)
        return true
    }
    func transcriptionEnded(_ id: WorkJobID, _ result: WorkEnding.Result?) async {
        guard order.contains(where: { $0.id == id }) else { return }
        ended.append((id, result))
        order.removeAll { $0.id == id }
        await changed()
    }

    // MARK: The order

    private func join(_ job: SavedTranscription) {
        guard !order.contains(where: { $0.id == job.id }) else { return }
        order.append(job)
        ask(job)
    }

    private func ticket(_ job: SavedTranscription) -> WorkTicket {
        WorkTicket(id: job.id, recordingID: job.recordingID, kind: .transcription, origin: job.origin)
    }

    private func ask(_ job: SavedTranscription) {
        questions[job.id, default: 0] += 1
        Task { [number = questions[job.id]] in
            let answer = await service.readiness(of: ticket(job))
            guard questions[job.id] == number else { return }
            readiness[job.id] = answer
            await changed()
        }
    }

    private var runnable: [SavedTranscription] {
        guard isActive, canBeRead, !isShortOfMemory || running != nil && !hasPiece else { return [] }
        return order.filter { readiness[$0.id] == .ready }
    }

    private func changed() async {
        hasChanged = true
        if pump == nil { pump = Task { await run() } }
        await gate.arrange(runnable.map(\.id))
        changes.send(snapshot())
    }

    private func run() async {
        while true {
            hasChanged = false
            await gate.arrange(runnable.map(\.id))
            if let lease = kept, runnable.isEmpty {
                if isActive || isShortOfMemory || !canBeRead { await free(lease) } else { keepForAWhile() }
            }
            guard let job = runnable.first else {
                if hasChanged { continue }
                pump = nil
                return
            }
            let lease = if let kept { await gate.pass(kept, to: job.id) } else { try? await gate.acquire(owner: "transcription", for: job.id) }
            guard let lease else { continue }
            guard runnable.first?.id == job.id else {
                if kept == nil { await gate.release(lease) } else { kept = lease }
                continue
            }
            (kept, running, hasPiece) = (nil, job.id, false)
            let turn = await service.perform(ticket(job), lease)
            if case .notReady(let answer) = turn.end { readiness[job.id] = answer }
            running = nil
            switch turn.model {
            case .closed: await gate.release(lease)
            case .loaded: kept = lease
            case .stuck: await leave(lease)
            }
            if isShortOfMemory, let kept { await free(kept) }
            isShortOfMemory = false
            await changed()
        }
    }

    private func free(_ lease: HeavyWorkGate.Lease) async {
        kept = nil
        if await service.letGo(lease) { await gate.release(lease) } else { await leave(lease) }
        isShortOfMemory = false
    }

    private func leave(_ lease: HeavyWorkGate.Lease) async {
        if endedEarly.remove(lease) != nil { await gate.release(lease) } else { stuck.insert(lease) }
    }

    private func keepForAWhile() {
        guard retention == nil else { return }
        retention = Task {
            guard (try? await sleep(.seconds(30))) != nil, let kept else { return }
            await free(kept)
        }
    }

    // MARK: What nobody here asks for

    func snapshot() -> WorkSnapshot {
        WorkSnapshot(jobs: order.map { job in
            let wait: WorkWait = if !isActive { .leftApp } else { switch readiness[job.id] {
            case .ready: .turn
            case .missing(let model): .needsModel(model)
            default: .checkingModel
            } }
            return WorkJob(
                id: job.id, recordingID: job.recordingID, kind: .transcription,
                state: job.id == running ? .preparing : .waiting(isActive && isShortOfMemory ? .lowMemory : wait)
            )
        }, isUnreadable: !canBeRead)
    }
    func snapshots() -> AsyncStream<WorkSnapshot> { changes.stream(initial: snapshot(), bufferingNewest: 1) }
    func endings() -> AsyncStream<WorkEnding> { AsyncStream { $0.finish() } }
    func add(_ kind: WorkKind, for id: RecordingID, _ request: WorkRequest, origin: WorkOrigin) -> WorkJobID { WorkJobID() }
    func job(_ kind: WorkKind, for id: RecordingID) -> WorkJobID? { order.first { $0.recordingID == id }?.id }
    func request(of id: WorkJobID) -> WorkRequest? { nil }
    func pieces(of id: WorkJobID) -> Data? { nil }
    func savePieces(_ pieces: Data, of id: WorkJobID) -> Bool { false }
    func finishedPiece(of id: WorkJobID, fraction: Double?) {}
    func setRequest(_ request: WorkRequest, of id: WorkJobID) {}
    func doNext(_ id: WorkJobID) {}
    func pause(_ id: WorkJobID) {}
    func resume(_ id: WorkJobID) {}
    func cancel(_ id: WorkJobID) {}
    func retry(_ id: WorkJobID) {}
    func dismiss(_ id: WorkJobID) {}
    func continueInLowPower() {}
}

extension HeavyWorkGate {
    /// Something of another kind has the device.
    func occupy() -> Lease? {
        let job = WorkJobID()
        arrange([job])
        return tryAcquire(owner: "summary", for: job)
    }
}
