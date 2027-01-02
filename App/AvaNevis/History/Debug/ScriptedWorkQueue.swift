#if DEBUG
import AVCore
import Foundation

/// The order of the work as a script says, for previews, the debug host and the tests.
/// It streams each change and writes down every command. No command changes what is shown.
actor ScriptedWorkQueue: WorkQueueService {
    enum Command: Hashable, Sendable {
        case doNext(WorkJobID), pause(WorkJobID), resume(WorkJobID), cancel(WorkJobID), retry(WorkJobID), dismiss(WorkJobID)
        case continueInLowPower, setAsideWasSeen
        case recordingWasDeleted(RecordingID)
    }

    private(set) var commands: [Command] = []
    private var current: WorkSnapshot
    private var error: WorkQueueError?
    private let changes = Broadcaster<WorkSnapshot>()
    private let ended = Broadcaster<WorkEnding>()

    init(_ snapshot: WorkSnapshot = WorkSnapshot(), error: WorkQueueError? = nil) {
        current = snapshot
        self.error = error
    }

    init(_ scene: Scene) { self.init(scene.snapshot, error: scene == .notSaved ? .notSaved : nil) }

    func show(_ snapshot: WorkSnapshot) {
        current = snapshot
        changes.send(snapshot)
    }

    /// Takes a job off the list as if it had ended.
    func end(_ id: WorkJobID, _ result: WorkEnding.Result = .done) {
        guard let job = current.jobs.first(where: { $0.id == id }) else { return }
        var next = current
        next.jobs.removeAll { $0.id == id }
        show(next)
        ended.send(WorkEnding(job: job, result: result))
    }

    func setError(_ error: WorkQueueError?) { self.error = error }

    func snapshot() -> WorkSnapshot { current }
    func snapshots() -> AsyncStream<WorkSnapshot> { changes.stream(initial: current) }
    func endings() -> AsyncStream<WorkEnding> { ended.stream() }

    func doNext(_ id: WorkJobID) throws(WorkQueueError) { try note(.doNext(id)) }
    func pause(_ id: WorkJobID) throws(WorkQueueError) { try note(.pause(id)) }
    func resume(_ id: WorkJobID) throws(WorkQueueError) { try note(.resume(id)) }
    func cancel(_ id: WorkJobID) throws(WorkQueueError) { try note(.cancel(id)) }
    func retry(_ id: WorkJobID) throws(WorkQueueError) { try note(.retry(id)) }
    func dismiss(_ id: WorkJobID) throws(WorkQueueError) { try note(.dismiss(id)) }
    func continueInLowPower() { commands.append(.continueInLowPower) }
    func recordingWasDeleted(_ id: RecordingID) { commands.append(.recordingWasDeleted(id)) }
    func setAsideWasSeen() { commands.append(.setAsideWasSeen) }

    private func note(_ command: Command) throws(WorkQueueError) {
        commands.append(command)
        if let error { throw error }
    }
}

extension ScriptedWorkQueue {
    /// Ready scenes. Downloads come from the model double (`ScriptedModelStore`).
    enum Scene: String, CaseIterable, Sendable {
        case empty
        /// One running job that can be measured, and one that cannot.
        case one, unmeasured
        /// One runs and three wait.
        case several
        /// Every reason to wait, one job each.
        case waits
        case pausing, allPaused
        case failedBesideWork, onlyFailed
        /// Saved work that cannot be read, and one damaged task beside work.
        case unreadable, setAside
        case lowPower, hot
        /// Speakers that follow the download of their model.
        case afterDownload
        /// Off screen in Low Power Mode: every job waits for it.
        case lowPowerPaused
        /// Like `one`; every command fails with `notSaved`.
        case notSaved

        var snapshot: WorkSnapshot {
            switch self {
            case .empty: WorkSnapshot()
            case .one, .notSaved: WorkSnapshot(jobs: [Self.running])
            case .unmeasured:
                WorkSnapshot(jobs: [Self.job(1, .speakers, .running(fraction: nil), canPause: true, pauseLosesProgress: true)])
            case .several: WorkSnapshot(jobs: [Self.running] + Self.waiting)
            case .waits: WorkSnapshot(jobs: Self.everyWait.enumerated().map { index, wait in
                Self.job(index + 1, WorkKind.allCases[index % 3], .waiting(wait), canPause: wait != .paused, canDoNext: wait == .turn)
            })
            case .pausing:
                WorkSnapshot(jobs: [with(Self.running) { $0.isPausing = true; $0.canPause = false }] + Self.waiting)
            case .allPaused: WorkSnapshot(jobs: (1...3).map {
                Self.job($0, WorkKind.allCases[$0 - 1], .waiting(.paused), savedFraction: $0 == 1 ? 0.42 : nil)
            })
            case .failedBesideWork: WorkSnapshot(jobs: [Self.running, Self.waiting[0], Self.failed])
            case .onlyFailed: WorkSnapshot(jobs: [Self.failed])
            case .unreadable: WorkSnapshot(isUnreadable: true)
            case .setAside: WorkSnapshot(jobs: [Self.running], hasSetAside: true)
            case .lowPower: WorkSnapshot(
                jobs: ([Self.running] + Self.waiting).map { with($0) { $0.runsAfterLeaving = true } }, isLowPower: true
            )
            case .lowPowerPaused: WorkSnapshot(
                jobs: (1...2).map { Self.job($0, WorkKind.allCases[$0 - 1], .waiting(.lowPower), canPause: true) }, isLowPower: true
            )
            case .afterDownload: WorkSnapshot(jobs: [Self.job(1, .speakers, .waiting(.needsModel(nil)), canPause: true)])
            case .hot: WorkSnapshot(jobs: (1...2).map { Self.job($0, WorkKind.allCases[$0 - 1], .waiting(.tooHot), canPause: true) })
            }
        }

        static let everyWait: [WorkWait] = [
            .recording, .tooHot, .lowMemory, .paused, .needs(.transcription), .needs(.speakers), .checkingModel,
            .needsModel(nil), .needsModel(ModelID(rawValue: "parakeet-v3")), .lowPower, .leftApp, .endedBySystem, .turn,
        ]

        static let running = job(1, .transcription, .running(fraction: 0.42), canPause: true, savedFraction: 0.4)
        static let waiting = [
            with(job(2, .transcription, .waiting(.turn), canPause: true)) { $0.isNext = true },
            job(3, .speakers, .waiting(.turn), canPause: true, canDoNext: true, pauseLosesProgress: true),
            job(4, .summary, .waiting(.needs(.speakers)), canPause: true),
        ]
        static let failed = job(9, .summary, .failed(WorkFailure(
            code: "MODEL_FAILED", message: "The model stopped unexpectedly.", technical: "decode failed (-3)", remedy: .retry
        )))

        /// The same id for the same number, so that a test can name a job.
        static func job(
            _ number: Int, _ kind: WorkKind, _ state: WorkState, canPause: Bool = false, canDoNext: Bool = false,
            pauseLosesProgress: Bool = false, savedFraction: Double? = nil
        ) -> WorkJob {
            WorkJob(
                id: WorkJobID(rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(number)))),
                recordingID: RecordingID("20261230_1200\(number < 10 ? "0" : "")\(number)"), kind: kind, state: state,
                canPause: canPause, canDoNext: canDoNext, pauseLosesProgress: pauseLosesProgress, savedFraction: savedFraction
            )
        }
    }
}

private func with(_ job: WorkJob, _ change: (inout WorkJob) -> Void) -> WorkJob {
    var job = job
    change(&job)
    return job
}
#endif
