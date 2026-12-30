import AVCore
import AVWork
import UIKit
import UserNotifications

/// A notification about model work or downloads. It names kinds and counts, never a recording,
/// a model's file or a word of a transcript: it can appear on a locked screen.
struct ModelAlert: Equatable, Sendable {
    /// One of each kind stands at a time: the newer takes its place.
    enum Kind: String, Sendable {
        case work = "model-work"
        case downloads = "model-downloads"
    }

    var kind: Kind
    var title: String
    var body = ""
    var destination: NotificationDestination
    /// It only corrects what stands there already.
    var isQuiet = false
    /// Says that work is paused: the one kind that is taken back.
    var isPause = false

    static func work(_ notice: WorkNotices.Notice, device: String) -> ModelAlert {
        switch notice {
        case .one(let kind, let recording):
            let title = switch kind {
            case .transcription: String(localized: "Transcript ready")
            case .speakers: String(localized: "Speakers found")
            case .summary: String(localized: "Summary ready")
            }
            return ModelAlert(kind: .work, title: title, destination: .recording(recording))
        case .oneFailed(let kind):
            return ModelAlert(kind: .work, title: QueueWording.failed(kind), destination: .queue)
        case .several(let done, let failed):
            let title = if failed == 0 {
                String(localized: "\(done) tasks finished")
            } else if done == 0 {
                String(localized: "\(failed) tasks failed")
            } else {
                String(localized: "\(done) finished · \(failed) failed")
            }
            return ModelAlert(kind: .work, title: title, destination: failed == 0 ? .library : .queue)
        case .paused(let reason):
            let title = reason == .lowPower ? QueueWording.lowPowerPaused : String(localized: "Work paused")
            let body = reason == .tooHot
                ? String(localized: "This \(device) is too hot. Open AvaNevis when it cools down.")
                : String(localized: "Open AvaNevis to continue.")
            return ModelAlert(kind: .work, title: title, body: body, destination: .queue, isPause: true)
        }
    }

    static func downloads(_ notice: DownloadNotices.Notice) -> ModelAlert {
        switch notice {
        case .one(let model):
            return ModelAlert(kind: .downloads, title: String(localized: "Download ready"), destination: .model(model))
        case .oneFailed(let update):
            let destination = update.map(NotificationDestination.model) ?? .queue
            return ModelAlert(kind: .downloads, title: QueueWording.downloadFailed, destination: destination)
        case .several(let ready, let failed, let queueShows):
            let title = if failed == 0 {
                String(localized: "\(ready.count) downloads ready")
            } else if ready.isEmpty {
                String(localized: "\(failed) downloads failed")
            } else {
                String(localized: "\(ready.count) finished · \(failed) failed")
            }
            // A failed update stands on no list but the models' own.
            let destination: NotificationDestination = queueShows ? .queue : .models(failed == 0 ? .holding(ready) : .all)
            return ModelAlert(kind: .downloads, title: title, destination: destination)
        }
    }

    private static let recordingKey = "recording", modelKey = "model"
    private static let thread = "models"
    /// The category of a pause, which leads to the queue.
    static let pauseCategory = "paused"
    private static let listPrefix = "models-"

    /// The user info holds ids only. Where a tap leads stands in the category, which has no
    /// actions of its own.
    var request: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = isQuiet ? nil : .default
        content.threadIdentifier = Self.thread
        switch destination {
        case .recording(let id): (content.categoryIdentifier, content.userInfo) = ("recording", [Self.recordingKey: id.rawValue])
        case .model(let id): (content.categoryIdentifier, content.userInfo) = ("model", [Self.modelKey: id.rawValue])
        case .library: content.categoryIdentifier = "library"
        case .queue: content.categoryIdentifier = isPause ? Self.pauseCategory : "queue"
        case .models(let list): content.categoryIdentifier = Self.listPrefix + list.rawValue
        }
        return UNNotificationRequest(identifier: kind.rawValue, content: content, trigger: nil)
    }

    /// Where a tap on a notification leads, or `nil` when it is another kind of notification.
    static func destination(of request: UNNotificationRequest) -> NotificationDestination? {
        guard Kind(rawValue: request.identifier) != nil else { return nil }
        let info = request.content.userInfo
        return switch request.content.categoryIdentifier {
        case "recording": (info[recordingKey] as? String).map { .recording(RecordingID($0)) }
        case "model": (info[modelKey] as? String).map { .model(ModelID(rawValue: $0)) }
        case "library": .library
        case "queue", pauseCategory: .queue
        case let category where category.hasPrefix(listPrefix):
            ModelList(rawValue: String(category.dropFirst(listPrefix.count))).map { .models($0) }
        default: nil
        }
    }
}

/// The system's calls. It never asks for permission: without it nothing appears.
struct ModelNotifier: Sendable {
    var post: @Sendable (ModelAlert) async -> Void
    var withdraw: @Sendable (ModelAlert.Kind) -> Void
    /// Whether a pause stands among the notifications, also one of an earlier run of the app.
    var showsPause: @Sendable () async -> Bool

    static let live = ModelNotifier(post: { alert in
        try? await UNUserNotificationCenter.current().add(alert.request)
    }, withdraw: { kind in
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [kind.rawValue])
        center.removeDeliveredNotifications(withIdentifiers: [kind.rawValue])
    }, showsPause: {
        await UNUserNotificationCenter.current().deliveredNotifications().contains {
            $0.request.identifier == ModelAlert.Kind.work.rawValue && $0.request.content.categoryIdentifier == ModelAlert.pauseCategory
        }
    })
}

/// Follows the work and the downloads for as long as the app runs and tells the person who has
/// left it. What is worth telling is decided in `WorkNotices` and `DownloadNotices`. The app
/// makes one and calls `start()`.
@MainActor
final class ModelNotifications {
    private let work: any WorkQueueService
    private let models: any ModelSetupService
    private let notifier: ModelNotifier
    private let isAppActive: @MainActor () -> Bool
    private let activations: @MainActor () -> AsyncStream<Void>
    /// News that belong together arrive one after the other: a look waits for this long.
    private let settle: @Sendable () async -> Void
    /// Asks the system not to suspend the app; returns what gives that back.
    private let holdTime: @MainActor () -> @MainActor () -> Void
    private let device: String

    private var workNotices = WorkNotices()
    private var downloadNotices = DownloadNotices()
    private var saysPaused = false
    /// Notifications about work so far. All of them have one place.
    private var workPosts = 0
    private var seen: Seen?
    private var followers: [Task<Void, Never>] = []
    private var looking: Task<Void, Never>?
    private var hasNews = false

    init(
        work: any WorkQueueService,
        models: any ModelSetupService,
        notifier: ModelNotifier = .live,
        isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
        activations: @escaping @MainActor () -> AsyncStream<Void> = ModelNotifications.systemActivations,
        settle: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(500)) },
        holdTime: @escaping @MainActor () -> @MainActor () -> Void = {
            let time = BackgroundTime("Model notification")
            return { time.end() }
        },
        device: String? = nil
    ) {
        self.work = work
        self.models = models
        self.notifier = notifier
        self.isAppActive = isAppActive
        self.activations = activations
        self.settle = settle
        self.holdTime = holdTime
        self.device = device ?? RecordWording.device
    }

    isolated deinit {
        followers.forEach { $0.cancel() }
        looking?.cancel()
    }

    static func systemActivations() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let listening = Task {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification).map({ _ in () }) {
                continuation.yield()
            }
        }
        continuation.onTermination = { _ in listening.cancel() }
        return stream
    }

    func start() {
        guard followers.isEmpty else { return }
        let activations = activations()
        // Also what an earlier run of the app left standing.
        if isAppActive() { opened() }
        followers = [
            Task { [weak self] in
                for await _ in activations { self?.opened() }
            },
            Task { [weak self, work] in
                // Both before the first news of either: no end of a job falls in between.
                let endings = await work.endings()
                let snapshots = await work.snapshots()
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { for await snapshot in snapshots { await self?.saw(snapshot) } }
                    group.addTask { for await ending in endings { await self?.saw(ending) } }
                }
            },
            Task { [weak self, models] in
                for model in await models.models() {
                    let states = await models.stateStream(of: model.id)
                    self?.follow(states, of: model.id)
                }
            },
        ]
    }

    private func saw(_ snapshot: WorkSnapshot) {
        let isActive = isAppActive()
        workNotices.saw(snapshot, isActive: isActive)
        // Progress alone comes again and again and changes nothing that is said. A look costs time
        // that the system has to grant.
        let news = Seen(snapshot, isActive: isActive)
        guard news != seen else { return }
        seen = news
        lookSoon()
    }

    /// What can lead to other words: everything about the jobs but how far they are.
    private struct Seen: Equatable {
        var isActive: Bool
        var jobs: [WorkJob]

        init(_ snapshot: WorkSnapshot, isActive: Bool) {
            self.isActive = isActive
            jobs = snapshot.jobs.map { job in
                var job = job
                if case .running = job.state { job.state = .running(fraction: nil) }
                job.savedFraction = nil
                return job
            }
        }
    }

    private func saw(_ ending: WorkEnding) {
        workNotices.saw(ending, isActive: isAppActive())
        lookSoon()
    }

    private func follow(_ states: AsyncStream<ModelSetupState>, of model: ModelID) {
        followers.append(Task { [weak self, models] in
            var wasDownloading = false
            for await state in states {
                let isCheck = state == .verifying ? await models.isCheckingInstalled(model) : false
                guard let self else { return }
                let installFailed = state == .updateRequired ? await models.lastInstallFailed(model) : false
                self.downloadNotices.saw(
                    state, of: model, isCheck: isCheck, installFailed: installFailed, isActive: self.isAppActive()
                )
                // Progress comes ten times a second and changes nothing that is said.
                let isDownloading = if case .downloading = state { true } else { false }
                if !(isDownloading && wasDownloading) { self.lookSoon() }
                wasDownloading = isDownloading
            }
        })
    }

    private func opened() {
        workNotices.opened()
        downloadNotices.opened()
        // Only the pause is over. What is ready or has failed stays until the person reads it.
        if saysPaused {
            saysPaused = false
            notifier.withdraw(.work)
        } else {
            let before = workPosts
            Task { [weak self, notifier] in
                // What was posted since took the pause's place, and stays.
                if await notifier.showsPause(), self?.workPosts == before { notifier.withdraw(.work) }
            }
        }
    }

    /// One look at a time, so that a notification is taken back only after it was posted.
    private func lookSoon() {
        hasNews = true
        guard looking == nil else { return }
        // Also while the app is on screen: it can be left before the look is over, and without
        // work or audio the system suspends it soon.
        let first = holdTime()
        looking = Task { [weak self, settle] in
            var release: (@MainActor () -> Void)? = first
            while let self, self.hasNews {
                await settle()
                self.hasNews = false
                await self.look()
                // Given back after each look: news that never stop must not use it up.
                release?()
                release = nil
                if self.hasNews { release = self.holdTime() }
            }
            release?()
            self?.looking = nil
        }
    }

    private func look() async {
        let isActive = isAppActive()
        switch workNotices.look(isActive: isActive) {
        case .post(let notice):
            var alert = ModelAlert.work(notice, device: device)
            let isPause = if case .paused = notice { true } else { false }
            alert.isQuiet = isPause && saysPaused
            saysPaused = isPause
            await post(alert)
        case .withdraw:
            saysPaused = false
            notifier.withdraw(.work)
        case nil:
            break
        }
        if let notice = downloadNotices.look(isActive: isAppActive()) { await post(.downloads(notice)) }
    }

    private func post(_ alert: ModelAlert) async {
        if alert.kind == .work { workPosts += 1 }
        await notifier.post(alert)
        // Opened while it was on its way.
        if alert.isPause, isAppActive() { notifier.withdraw(.work) }
    }
}
