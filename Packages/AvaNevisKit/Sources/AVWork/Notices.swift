import AVCore

// What is worth a notification, decided from the news of the work and the downloads alone. The
// app has the words and posts it. Each is told everything as it happens and asked a moment later,
// when the news that belong together have arrived: the end of a job and the list without it can
// come in either order.

/// Model work: one notification when a batch is over, or one that it is paused.
public struct WorkNotices: Sendable {
    public enum Reason: Hashable, Sendable { case lowPower, tooHot, other }

    public enum Notice: Hashable, Sendable {
        case one(WorkKind, RecordingID)
        case oneFailed(WorkKind)
        case several(done: Int, failed: Int)
        /// Work that ran after the app was left cannot go on without the person.
        case paused(Reason)
    }

    public enum Change: Hashable, Sendable {
        case post(Notice)
        /// The pause that was said is over.
        case withdraw
    }

    private var jobs: [WorkJob] = []
    /// What has ended since the last notification, unseen.
    private var results: [WorkEnding] = []
    /// Jobs that could go on after leaving, seen while the app was away.
    private var carried: Set<WorkJobID> = []
    private var said: Reason?

    public init() {}

    public mutating func saw(_ snapshot: WorkSnapshot, isActive: Bool) {
        // Also what the list before promised: leaving changes nothing in it, and the system can
        // end a run before the next news.
        if !isActive { carried.formUnion((jobs + snapshot.jobs).filter(\.runsAfterLeaving).map(\.id)) }
        jobs = snapshot.jobs
    }

    public mutating func saw(_ ending: WorkEnding, isActive: Bool) {
        // Seen already, and a cancelled job is nothing to tell.
        guard !isActive, ending.result != .cancelled else { return }
        results.append(ending)
    }

    /// The person has the app in front of them. It shows all of it itself.
    public mutating func opened() {
        results = []
        carried = []
        said = nil
    }

    public mutating func look(isActive: Bool) -> Change? {
        if isActive {
            opened()
            return nil
        }
        let unfinished = jobs.filter { if case .failed = $0.state { false } else { true } }
        if !unfinished.contains(where: { goesOn($0, among: unfinished) }) {
            let held = unfinished.filter { carried.contains($0.id) && isStopped($0) }
            if !held.isEmpty {
                let reason = Self.reason(held)
                guard reason != said else { return nil }
                said = reason
                return .post(.paused(reason))
            }
            if let notice = Self.notice(of: results) {
                results = []
                said = nil
                return .post(notice)
            }
        }
        guard said != nil else { return nil }
        said = nil
        return .withdraw
    }

    /// Whether it gets on without anybody doing anything, with the app away.
    private func goesOn(_ job: WorkJob, among unfinished: [WorkJob]) -> Bool {
        switch job.state {
        case .preparing, .running, .saving: true
        case .failed: false
        case .waiting(let wait):
            switch wait {
            case .recording, .lowMemory, .checkingModel, .turn: true
            case .needs(let kind):
                unfinished.first { $0.kind == kind && $0.recordingID == job.recordingID }.map { goesOn($0, among: unfinished) } ?? true
            case .tooHot, .paused, .needsModel, .lowPower, .leftApp, .endedBySystem: false
            }
        }
    }

    /// Waits that are worth a word. Once it was said, the ordinary pause at leaving keeps it true.
    private func isStopped(_ job: WorkJob) -> Bool {
        guard case .waiting(let wait) = job.state else { return false }
        return switch wait {
        case .endedBySystem, .lowPower, .tooHot, .needsModel: true
        case .leftApp: said != nil
        case .recording, .lowMemory, .paused, .needs, .checkingModel, .turn: false
        }
    }

    private static func reason(_ held: [WorkJob]) -> Reason {
        if held.contains(where: { $0.state == .waiting(.tooHot) }) { return .tooHot }
        return held.contains(where: { $0.state == .waiting(.lowPower) }) ? .lowPower : .other
    }

    private static func notice(of results: [WorkEnding]) -> Notice? {
        guard let first = results.first else { return nil }
        let failed = results.count { if case .failed = $0.result { true } else { false } }
        guard results.count == 1 else { return .several(done: results.count - failed, failed: failed) }
        return failed == 0 ? .one(first.job.kind, first.job.recordingID) : .oneFailed(first.job.kind)
    }
}

/// Downloads: one notification when all that were on their way have been checked and installed,
/// or have failed.
public struct DownloadNotices: Sendable {
    public enum Notice: Hashable, Sendable {
        case one(ModelID)
        /// `update`: a failed update, which only the model's own page shows.
        case oneFailed(update: ModelID?)
        /// `queueShows`: one of the failed is listed there.
        case several(ready: [ModelID], failed: Int, queueShows: Bool)
    }

    private var states: [ModelID: ModelSetupState] = [:]
    private var underWay: Set<ModelID> = []
    private var ready: [ModelID] = []
    private var failed = 0
    private var failedUpdates: [ModelID] = []

    public init() {}

    /// - Parameters:
    ///   - isCheck: `verifying` is a check of installed files somebody asked for.
    ///   - installFailed: an `updateRequired` that a failure led to, not a cancel.
    public mutating func saw(
        _ state: ModelSetupState, of model: ModelID, isCheck: Bool = false, installFailed: Bool = false, isActive: Bool
    ) {
        let before = states.updateValue(state, forKey: model)
        switch state {
        case .waiting, .downloading:
            underWay.insert(model)
        case .verifying:
            // Of files that are usable, it is a check.
            if !isCheck, before?.isUsable != true { underWay.insert(model) }
        case .ready, .preparing:
            if underWay.remove(model) != nil, !isActive { ready.append(model) }
        case .failed:
            if underWay.remove(model) != nil, !isActive { failed += 1 }
        case .updateRequired where installFailed:
            if underWay.remove(model) != nil, !isActive { failedUpdates.append(model) }
        case .notInstalled, .updateRequired, .removing:
            // Cancelled: nothing to tell.
            underWay.remove(model)
        }
    }

    public mutating func opened() { (ready, failed, failedUpdates) = ([], 0, []) }

    public mutating func look(isActive: Bool) -> Notice? {
        if isActive {
            opened()
            return nil
        }
        let failures = failed + failedUpdates.count
        guard underWay.isEmpty, !ready.isEmpty || failures > 0 else { return nil }
        defer { opened() }
        if ready.count == 1, failures == 0 { return .one(ready[0]) }
        if ready.isEmpty, failures == 1 { return .oneFailed(update: failedUpdates.first) }
        return .several(ready: ready, failed: failures, queueShows: failed > 0)
    }
}
