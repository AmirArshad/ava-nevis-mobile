import AVCore
import Foundation

/// What the system's own activity says about a run. It has no place for the name of a recording.
public struct RunActivity: Hashable, Sendable {
    public enum Stage: Hashable, Sendable { case waiting, loading, working, saving }

    public var kind: WorkKind
    public var stage: Stage
    /// Which of the run's jobs this is, from 1 on, and how many there are.
    public var number: Int
    public var count: Int

    public init(kind: WorkKind, stage: Stage, number: Int, count: Int) {
        self.kind = kind
        self.stage = stage
        self.number = number
        self.count = count
    }
}

/// How the app asks the system for time after it is left. The app has one of its own; tests have a double.
public protocol RunScheduler: Sendable {
    /// Whether work after leaving may use the graphics chip on this device.
    var offersGraphics: Bool { get }

    /// Asks for a task, only while the app is on screen. `false`: refused, and neither of the two is called.
    ///
    /// - Parameters:
    ///   - granted: The task has begun. Only from then on may work go on after leaving.
    ///   - expired: The system or the person ended it. It still has to be completed.
    func submit(
        _ run: UUID, _ activity: RunActivity, needsGraphics: Bool,
        granted: @escaping @Sendable (any RunTask) -> Void, expired: @escaping @Sendable () -> Void
    ) async -> Bool

    /// The run ended before its task began.
    func withdraw(_ run: UUID)
}

/// A task that the system has begun.
public protocol RunTask: Sendable {
    /// Without reports the system ends it.
    func report(_ completed: Int, of total: Int)
    func show(_ activity: RunActivity)
    /// Exactly once.
    func complete(success: Bool)
}

/// One run of the queue that may go on after the app is left: what belongs to it, how far it is, and
/// the one place that completes its task. Only `WorkQueue` has one.
final class BackgroundRun {
    /// Of each job.
    static let units = 100

    let id = UUID()
    let hasGraphics: Bool
    var isAskedFor = false
    /// Its work had to stop when it ended. Then the model has to go, or the time to pass, before it is
    /// completed. Otherwise the work goes on on screen without a task.
    var mustClose = false
    /// What the person acted on since it began, and the speakers that follow from it.
    private(set) var unfinished: [WorkJobID] = []
    /// Of the unfinished ones.
    private var moved: [WorkJobID: Int] = [:]
    private var endedCount = 0
    /// Failed, cancelled or gone, and not done since.
    private var undone: Set<WorkJobID> = []
    private var task: (any RunTask)?
    private(set) var isCompleted = false
    private var reported: (completed: Int, total: Int)?
    private var shown: RunActivity?

    init(hasGraphics: Bool) { self.hasGraphics = hasGraphics }

    /// The system has begun its task. That a submission was accepted is not enough.
    var isGranted: Bool { task != nil }
    var isSuccess: Bool { unfinished.isEmpty && undone.isEmpty && endedCount > 0 }
    var count: Int { unfinished.count + endedCount }
    var number: Int { min(endedCount + 1, count) }

    func join(_ id: WorkJobID) { if !unfinished.contains(id) { unfinished.append(id) } }

    /// A search for speakers can begin anew. What was shown stays then.
    func moved(_ id: WorkJobID, to fraction: Double) {
        guard unfinished.contains(id), fraction.isFinite else { return }
        moved[id] = max(moved[id] ?? 0, Int(min(1, max(0, fraction)) * Double(Self.units)))
    }

    /// Nothing is left to do for it, whatever became of it.
    func ended(_ id: WorkJobID, isDone: Bool) {
        guard let index = unfinished.firstIndex(of: id) else { return }
        unfinished.remove(at: index)
        moved[id] = nil
        endedCount += 1
        if isDone { undone.remove(id) } else { undone.insert(id) }
    }

    func begin(_ task: any RunTask) { self.task = task }

    /// Tells the system what is new.
    func report(_ activity: RunActivity?) {
        guard let task, !isCompleted else { return }
        let now = (completed: endedCount * Self.units + moved.values.reduce(0, +), total: count * Self.units)
        if reported.map({ $0 != now }) ?? true {
            reported = now
            task.report(now.completed, of: now.total)
        }
        if let activity, activity != shown {
            shown = activity
            task.show(activity)
        }
    }

    /// Whoever comes second changes nothing.
    func complete() {
        guard !isCompleted else { return }
        isCompleted = true
        task?.complete(success: isSuccess)
    }
}
