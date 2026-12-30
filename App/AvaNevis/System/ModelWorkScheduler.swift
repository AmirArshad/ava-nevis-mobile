import AVCore
import AVWork
@preconcurrency import BackgroundTasks
import Foundation

/// Asks the system to let model work go on after the app is left (`BGContinuedProcessingTask`), and
/// passes on what it says. When to ask, and when it is over, is decided by `WorkQueue`.
final class ModelWorkScheduler: RunScheduler {
    /// `nil` on the simulator, which does no work in the background.
    static let live: ModelWorkScheduler? = {
        #if targetEnvironment(simulator)
        nil
        #else
        ModelWorkScheduler()
        #endif
    }()

    private let queue = DispatchQueue(label: "ModelWorkScheduler")

    var offersGraphics: Bool { BGTaskScheduler.supportedResources.contains(.gpu) }

    /// Fits `BGTaskSchedulerPermittedIdentifiers`. Another one for each run: the system ends an app that
    /// registers one twice.
    private func identifier(_ run: UUID) -> String { "\(Bundle.main.bundleIdentifier ?? "").work.\(run.uuidString)" }

    func submit(
        _ run: UUID, _ activity: RunActivity, needsGraphics: Bool,
        granted: @escaping @Sendable (any RunTask) -> Void, expired: @escaping @Sendable () -> Void
    ) async -> Bool {
        let scheduler = BGTaskScheduler.shared, identifier = identifier(run)
        // `false` when Info.plist does not permit it.
        guard scheduler.register(forTaskWithIdentifier: identifier, using: queue, launchHandler: { task in
            guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
            // Before this returns: without a handler the system calls the task unsuccessful at once.
            task.expirationHandler = expired
            granted(SystemTask(task))
        }) else { return false }
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: ModelWorkWording.title(of: activity), subtitle: ModelWorkWording.subtitle(of: activity)
        )
        // Refused is better than later: the app has to know what to say.
        request.strategy = .fail
        if needsGraphics { request.requiredResources = .gpu }
        do {
            if #available(iOS 27, *) { try await scheduler.submitTaskRequest(request) } else { try scheduler.submit(request) }
            return true
        } catch { return false }
    }

    func withdraw(_ run: UUID) { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier(run)) }

    /// `BGTask` says nothing about threads, so one call at a time.
    private final class SystemTask: RunTask, @unchecked Sendable {
        private let task: BGContinuedProcessingTask
        private let lock = NSLock()

        init(_ task: BGContinuedProcessingTask) { self.task = task }

        func report(_ completed: Int, of total: Int) {
            lock.withLock {
                task.progress.totalUnitCount = Int64(total)
                task.progress.completedUnitCount = Int64(completed)
            }
        }

        func show(_ activity: RunActivity) {
            lock.withLock { task.updateTitle(ModelWorkWording.title(of: activity), subtitle: ModelWorkWording.subtitle(of: activity)) }
        }

        func complete(success: Bool) { lock.withLock { task.setTaskCompleted(success: success) } }
    }
}

/// The words of the system's activity. Anybody can read it on the Lock Screen: only the kind of work, its
/// stage and counts.
enum ModelWorkWording {
    /// The name of the work, not that it is being done: it can wait, and the words stay while iOS has frozen the app.
    static func title(of activity: RunActivity) -> String { QueueWording.kind(activity.kind) }

    /// One task alone says what it is doing; of several, which one it is.
    static func subtitle(of activity: RunActivity) -> String {
        if activity.count > 1 {
            return activity.stage == .waiting
                ? String(localized: "Task \(activity.number) of \(activity.count) · Waiting")
                : String(localized: "Task \(activity.number) of \(activity.count) · May pause")
        }
        return switch activity.stage {
        case .waiting: QueueWording.waitingSection
        case .loading: QueueWording.loadingModel
        // Not that it is in progress: iOS can freeze the app without a word, and then this stays there.
        case .working: String(localized: "May pause until you open AvaNevis")
        case .saving: QueueWording.saving
        }
    }
}
