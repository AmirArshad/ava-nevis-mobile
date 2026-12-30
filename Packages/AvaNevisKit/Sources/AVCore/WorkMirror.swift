import Foundation

/// Between a service of speakers or summaries and the order of all model work: takes what people
/// ask for to the order, and says what the order knows about the jobs in the words of the service.
/// It keeps nothing that the order does not have.
public actor WorkMirror<State: Hashable & Sendable, Update: Sendable> {
    private let kind: WorkKind
    private let completed: State
    /// With the kind of the job that has the device now.
    private let words: @Sendable (WorkJob, WorkKind?) -> State
    private let update: @Sendable (RecordingID, State?) -> Update
    private weak var desk: (any WorkDesk)?
    private var shown: [RecordingID: (job: WorkJobID, state: State)] = [:]
    /// What the service says about the running job beyond its fraction.
    private var detail: (job: WorkJobID, state: State)?
    private var asked = 0, answered = 0
    private var following: Task<Void, Never>?
    private let updates = Broadcaster<Update>()

    public init(
        _ kind: WorkKind, completed: State, words: @escaping @Sendable (WorkJob, WorkKind?) -> State,
        update: @escaping @Sendable (RecordingID, State?) -> Update
    ) {
        self.kind = kind
        self.completed = completed
        self.words = words
        self.update = update
    }

    deinit {
        following?.cancel()
        updates.finish()
    }

    public func follow(_ desk: any WorkDesk) async {
        self.desk = desk
        let snapshots = await desk.snapshots()
        following?.cancel()
        following = Task { [weak self] in for await _ in snapshots { await self?.look() } }
    }

    /// The job is on disk when this returns, or it is shown as failed.
    public func start(_ id: RecordingID, _ request: WorkRequest) async {
        await desk?.add(kind, for: id, request, origin: .person)
        await look()
    }

    /// Also takes a failed one off the list. While the result is being saved it does nothing.
    public func cancel(_ id: RecordingID) async {
        if let job = await desk?.job(kind, for: id) { try? await desk?.cancel(job) }
        await look()
    }

    /// Tells the order how far the running job is, and shows `state` for it.
    public func isRunning(_ job: WorkTicket, as state: State, fraction: Double?) async {
        detail = (job.id, state)
        await desk?.isRunning(job.id, fraction: fraction)
        await look()
    }

    /// What is kept with the job that is not finished, or that failed last.
    public func request(for id: RecordingID) async -> WorkRequest? {
        guard let desk, let job = await desk.job(kind, for: id) else { return nil }
        return await desk.request(of: job)
    }

    /// The result is in the library. Before the order hears it, which then forgets the job.
    public func isDone(_ job: WorkTicket) {
        shown[job.recordingID] = (job.id, completed)
        updates.send(update(job.recordingID, completed))
    }

    public var states: [RecordingID: State] { shown.mapValues(\.state) }
    public func state(for id: RecordingID) -> State? { shown[id]?.state }
    public func changes() -> AsyncStream<Update> { updates.stream(bufferingNewest: 256) }

    /// Asks anew each time: a snapshot out of the stream can be older than what a person just did.
    private func look() async {
        guard let desk else { return }
        asked += 1
        let number = asked
        let snapshot = await desk.snapshot()
        // What was asked for later is newer, and every later change is followed by a look of its own.
        guard number > answered else { return }
        answered = number
        show(snapshot)
    }

    private func show(_ snapshot: WorkSnapshot) {
        let runs = snapshot.jobs.first { switch $0.state { case .preparing, .running, .saving: true; case .waiting, .failed: false } }?.kind
        var left = Set(shown.keys)
        // Failed ones are last: an unfinished job of the same recording counts.
        for job in snapshot.jobs where job.kind == kind {
            guard left.remove(job.recordingID) != nil || shown[job.recordingID] == nil else { continue }
            var state = words(job, runs)
            if case .running = job.state, let detail, detail.job == job.id { state = detail.state }
            let before = shown[job.recordingID]
            if let before, before.job == job.id, before.state == completed || before.state == state { continue }
            shown[job.recordingID] = (job.id, state)
            if before?.state != state { updates.send(update(job.recordingID, state)) }
        }
        for id in left {
            // Its end was told already.
            if shown.removeValue(forKey: id)?.state != completed { updates.send(update(id, nil)) }
        }
    }
}
