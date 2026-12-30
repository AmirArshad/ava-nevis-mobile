import AVCore
import AVModels
import AVWork
import Foundation
import Testing
import UserNotifications
@testable import AvaNevis

@MainActor
@Suite struct ModelNotificationsTests {
    private actor Sent {
        private(set) var alerts: [ModelAlert] = []
        private(set) var withdrawn: [ModelAlert.Kind] = []
        private(set) var looks = 0
        func add(_ alert: ModelAlert) { alerts.append(alert) }
        func took(_ kind: ModelAlert.Kind) { withdrawn.append(kind) }
        func looked() { looks += 1 }
    }

    @MainActor private final class Screen { var isActive = false }

    private let sent = Sent()
    private let screen = Screen()
    private let activations: AsyncStream<Void>
    private let activate: AsyncStream<Void>.Continuation

    init() { (activations, activate) = AsyncStream.makeStream(of: Void.self) }

    private func follower(work: ScriptedWorkQueue, models: ScriptedModelStore = ScriptedModelStore()) -> ModelNotifications {
        let sent = sent, screen = screen, activations = activations
        let follower = ModelNotifications(
            work: work, models: models,
            notifier: ModelNotifier(post: { await sent.add($0) }, withdraw: { kind in Task { await sent.took(kind) } }),
            isAppActive: { screen.isActive },
            activations: { activations },
            settle: {
                for _ in 0..<50 { await Task.yield() }
                await sent.looked()
            },
            device: "iPhone"
        )
        follower.start()
        return follower
    }

    private let running = ScriptedWorkQueue.Scene.job(1, .transcription, .running(fraction: nil))

    /// The first look comes with the first snapshot: from then on the ends are heard.
    private func followed(_ work: ScriptedWorkQueue) async -> ModelNotifications {
        let follower = follower(work: work)
        #expect(await becomesTrue { await sent.looks > 0 })
        return follower
    }

    @Test func aBatchThatEndsWhileAwayIsSaidOnce() async {
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [running]))
        let follower = await followed(work)
        await work.end(running.id)
        #expect(await becomesTrue { await !sent.alerts.isEmpty })
        #expect(await sent.alerts == [ModelAlert(kind: .work, title: "Transcript ready", destination: .recording(running.recordingID))])
        withExtendedLifetime(follower) {}
    }

    @Test func nothingIsPostedWhileTheAppIsOpen() async {
        screen.isActive = true
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [running]))
        let follower = await followed(work)
        let looks = await sent.looks
        await work.end(running.id)
        #expect(await becomesTrue { await sent.looks > looks })
        #expect(await sent.alerts.isEmpty)
        withExtendedLifetime(follower) {}
    }

    @Test func openingTheAppTakesTheWorkNotificationBack() async {
        let follower = follower(work: ScriptedWorkQueue())
        activate.yield()
        #expect(await becomesTrue { await sent.withdrawn == [.work] })
        withExtendedLifetime(follower) {}
    }

    @Test func aDownloadIsSaidOnceItIsChecked() async {
        let models = ScriptedModelStore(separate: [:])
        let follower = follower(work: ScriptedWorkQueue(), models: models)
        let model = ModelCatalogue.summaryGemma
        #expect(await becomesTrue {
            await models.set(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5), of: model)
            for _ in 0..<20 { await Task.yield() }
            await models.set(.ready, of: model)
            for _ in 0..<20 { await Task.yield() }
            return await !sent.alerts.isEmpty
        })
        #expect(await sent.alerts.first == ModelAlert(kind: .downloads, title: "Download ready", destination: .model(model)))
        withExtendedLifetime(follower) {}
    }

    // MARK: What is in a notification

    nonisolated private static let everyDestination: [NotificationDestination] = [
        .recording(RecordingID("20261230_120000")), .model(ModelID(rawValue: "m")), .library, .queue, .models,
    ]

    @Test(arguments: everyDestination)
    func aTapFindsItsWayBackFromTheRequest(_ destination: NotificationDestination) {
        let request = ModelAlert(kind: .work, title: "T", destination: destination).request
        #expect(ModelAlert.destination(of: request) == destination)
        #expect(request.content.threadIdentifier == "models")
        // Ids only.
        #expect(request.content.userInfo.count <= 1)
    }

    @Test func anotherNotificationLeadsNowhereHere() {
        let request = UNNotificationRequest(identifier: "recording-state", content: UNMutableNotificationContent(), trigger: nil)
        #expect(ModelAlert.destination(of: request) == nil)
    }

    @Test(arguments: [
        (WorkNotices.Notice.one(.speakers, RecordingID("r")), "Speakers found", NotificationDestination.recording(RecordingID("r"))),
        (.one(.summary, RecordingID("r")), "Summary ready", .recording(RecordingID("r"))),
        (.oneFailed(.summary), "Summary failed", .queue),
        (.several(done: 3, failed: 0), "3 tasks finished", .library),
        (.several(done: 2, failed: 1), "2 finished · 1 failed", .queue),
        (.several(done: 0, failed: 2), "2 tasks failed", .queue),
        (.paused(.other), "Work paused", .queue),
    ])
    func workIsSaidInKindsAndCounts(_ notice: WorkNotices.Notice, _ title: String, _ destination: NotificationDestination) {
        let alert = ModelAlert.work(notice, device: "iPhone")
        #expect(alert.title == title)
        #expect(alert.destination == destination)
    }

    @Test(arguments: [
        (WorkNotices.Reason.other, "Open AvaNevis to continue."),
        (.lowPower, "Paused in Low Power Mode. Open AvaNevis to continue."),
        (.tooHot, "This iPhone is too hot. Open AvaNevis to continue."),
    ])
    func aPauseSaysItsReason(_ reason: WorkNotices.Reason, _ body: String) {
        #expect(ModelAlert.work(.paused(reason), device: "iPhone").body == body)
    }

    @Test(arguments: [
        (DownloadNotices.Notice.oneFailed, "Download failed", NotificationDestination.queue),
        (.several(ready: 2, failed: 0), "2 downloads ready", .models),
        (.several(ready: 1, failed: 1), "1 finished · 1 failed", .queue),
        (.several(ready: 0, failed: 2), "2 downloads failed", .queue),
    ])
    func downloadsAreCounted(_ notice: DownloadNotices.Notice, _ title: String, _ destination: NotificationDestination) {
        let alert = ModelAlert.downloads(notice)
        #expect(alert.title == title)
        #expect(alert.destination == destination)
    }

    // MARK: A tap

    @MainActor private final class Door { var access = RecordingStartAccess.loading }

    @Test func aTapWaitsForTheLockAndIsActedOnOnce() {
        let door = Door()
        let routes = NotificationRoutes { door.access }
        routes.tapped(.queue)
        #expect(routes.take() == nil)
        door.access = .locked
        #expect(routes.take() == nil)
        door.access = .open
        #expect(routes.ready == .queue)
        #expect(routes.take() == .queue)
        #expect(routes.take() == nil)
    }

    @Test func whatIsGoneLeadsToLibrary() async {
        let models = ScriptedModelStore()
        let library = EmptyLibrary()
        let gone = NotificationDestination.recording(RecordingID("20261230_120000"))
        #expect(await gone.resolved(library: library, models: models) == .library)
        let unknown = NotificationDestination.model(ModelID(rawValue: "gone"))
        #expect(await unknown.resolved(library: library, models: models) == .library)
        let known = NotificationDestination.model(ModelCatalogue.summaryGemma)
        #expect(await known.resolved(library: library, models: models) == known)
        #expect(await NotificationDestination.queue.resolved(library: library, models: models) == .queue)
    }

    /// The system may put the app to sleep once it hears that the answer is done.
    @Test(arguments: [(UNNotificationDefaultActionIdentifier, ["tap", "done"]), (UNNotificationDismissActionIdentifier, ["done"])])
    func theSystemHearsAfterTheTapIsPassedOn(_ action: String, _ expected: [String]) async {
        let log = Log()
        let taps = NotificationTaps(onTap: { _ in }, onRoute: { _ in log.lines.append("tap") })
        taps.answer(action: action, file: nil, destination: .queue) {
            MainActor.assumeIsolated { log.lines.append("done") }
        }
        #expect(await becomesTrue { log.lines.contains("done") })
        #expect(log.lines == expected)
    }

    @MainActor private final class Log { var lines: [String] = [] }
}
