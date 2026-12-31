import AVCore
import AVModels
import AVWork
import Foundation
import SwiftUI
import Testing
import UserNotifications
@testable import AvaNevis

@MainActor
@Suite struct ModelNotificationsTests {
    private actor Sent {
        private(set) var alerts: [ModelAlert] = []
        private(set) var withdrawn: [ModelAlert.Kind] = []
        private(set) var looks = 0
        var pauseStands = false
        func stand() { pauseStands = true }
        /// The answer about a pause, held until it is let go.
        private(set) var questions: [CheckedContinuation<Void, Never>] = []
        var isHeld = false
        func hold() { isHeld = true }
        func answer() async -> Bool {
            if isHeld { await withCheckedContinuation { questions.append($0) } }
            return pauseStands
        }
        func letGo() { questions.forEach { $0.resume() }; questions = [] }
        func add(_ alert: ModelAlert) { alerts.append(alert) }
        func took(_ kind: ModelAlert.Kind) { withdrawn.append(kind) }
        func looked() { looks += 1 }
    }

    @MainActor private final class Screen {
        var isActive = false
        var held = 0 { didSet { mostHeld = max(mostHeld, held) } }
        private(set) var mostHeld = 0
    }

    private let sent = Sent()
    private let screen = Screen()
    private let activations: AsyncStream<Void>
    private let activate: AsyncStream<Void>.Continuation

    init() { (activations, activate) = AsyncStream.makeStream(of: Void.self) }

    private func follower(work: ScriptedWorkQueue, models: ScriptedModelStore = ScriptedModelStore()) -> ModelNotifications {
        let sent = sent, screen = screen, activations = activations
        let follower = ModelNotifications(
            work: work, models: models,
            notifier: ModelNotifier(
                post: { await sent.add($0) }, withdraw: { kind in Task { await sent.took(kind) } },
                showsPause: { await sent.answer() }
            ),
            isAppActive: { screen.isActive },
            activations: { activations },
            settle: {
                for _ in 0..<50 { await Task.yield() }
                await sent.looked()
            },
            holdTime: {
                screen.held += 1
                return { screen.held -= 1 }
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

    @Test func openingTheAppTakesBackAPauseAndNothingElse() async {
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [running]))
        let follower = await followed(work)
        await work.end(running.id)
        #expect(await becomesTrue { await !sent.alerts.isEmpty })
        // A result stands there: it stays.
        activate.yield()
        for _ in 0..<50 { await Task.yield() }
        #expect(await sent.withdrawn.isEmpty)

        await sent.stand()
        activate.yield()
        #expect(await becomesTrue { await sent.withdrawn == [.work] })
        withExtendedLifetime(follower) {}
    }

    /// The question whether a pause stands takes a while. Meanwhile the app is left and a result takes its place.
    @Test func aResultThatCameMeanwhileIsNotTakenBackAsAPause() async {
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [running]))
        let follower = await followed(work)
        await sent.stand()
        await sent.hold()
        activate.yield()
        #expect(await becomesTrue { await !sent.questions.isEmpty })
        await work.end(running.id)
        #expect(await becomesTrue { await !sent.alerts.isEmpty })
        await sent.letGo()
        for _ in 0..<50 { await Task.yield() }
        #expect(await sent.withdrawn.isEmpty)
        withExtendedLifetime(follower) {}
    }

    /// A long transcription tells how far it is hundreds of times.
    @Test func progressAloneAsksForNoTimeOfTheSystem() async {
        screen.isActive = true
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [running]))
        let follower = await followed(work)
        // The first states of the models come in one by one and are news too.
        var looks = 0
        #expect(await becomesTrue {
            let before = await sent.looks
            for _ in 0..<500 { await Task.yield() }
            looks = await sent.looks
            return looks == before && screen.held == 0
        })
        for step in 1...20 {
            await work.show(WorkSnapshot(jobs: [ScriptedWorkQueue.Scene.job(1, .transcription, .running(fraction: Double(step) / 20))]))
        }
        for _ in 0..<500 { await Task.yield() }
        #expect(await sent.looks == looks)
        // The same list once the app is away is news.
        screen.isActive = false
        await work.show(WorkSnapshot(jobs: [running]))
        #expect(await becomesTrue { await sent.looks > looks })
        withExtendedLifetime(follower) {}
    }

    /// The app can be left before a look that began on screen is over.
    @Test func timeIsHeldForAPendingLookAndGivenBack() async {
        screen.isActive = true
        let follower = follower(work: ScriptedWorkQueue())
        // It is short, so not caught in the act.
        #expect(await becomesTrue { screen.mostHeld > 0 && screen.held == 0 })
        #expect(screen.mostHeld == 1)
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
        .recording(RecordingID("20261230_120000")), .model(ModelID(rawValue: "m")), .library, .queue,
        .models(.all), .models(.speakers),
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
        (WorkNotices.Reason.other, "Work paused", "Open AvaNevis to continue."),
        (.lowPower, "Paused in Low Power Mode", "Open AvaNevis to continue."),
        (.tooHot, "Work paused", "This iPhone is too hot. Open AvaNevis when it cools down."),
    ])
    func aPauseSaysItsReason(_ reason: WorkNotices.Reason, _ title: String, _ body: String) {
        let alert = ModelAlert.work(.paused(reason), device: "iPhone")
        #expect(alert.title == title && alert.body == body)
    }

    @Test func oneTaskIsNotSaidAsSeveral() {
        #expect(ModelAlert.work(.several(done: 1, failed: 0), device: "iPhone").title == "1 task finished")
        #expect(ModelAlert.work(.several(done: 0, failed: 1), device: "iPhone").title == "1 task failed")
        #expect(ModelAlert.downloads(.several(ready: [ModelCatalogue.speakers], failed: 0, queueShows: false)).title == "1 download ready")
        #expect(ModelAlert.downloads(.several(ready: [], failed: 1, queueShows: false)).title == "1 download failed")
    }

    @Test func theSystemsActivitySaysWhichOfSeveralTasksRuns() {
        let one = RunActivity(kind: .summary, stage: .working, number: 1, count: 1)
        #expect(ModelWorkWording.title(of: one) == "Summary" && ModelWorkWording.subtitle(of: one) == "May pause until you open AvaNevis")
        let second = RunActivity(kind: .summary, stage: .loading, number: 2, count: 3)
        #expect(ModelWorkWording.subtitle(of: second) == "Task 2 of 3 · May pause")
        for stage in [RunActivity.Stage.loading, .saving] {
            #expect(ModelWorkWording.subtitle(of: RunActivity(kind: .summary, stage: stage, number: 1, count: 1)).contains("May pause"))
        }
        // Behind one that cannot go on off screen.
        let waiting = RunActivity(kind: .transcription, stage: .waiting, number: 1, count: 2)
        #expect(ModelWorkWording.title(of: waiting) == "Transcription" && ModelWorkWording.subtitle(of: waiting) == "Task 1 of 2 · Waiting")
    }

    @Test(arguments: [
        (DownloadNotices.Notice.oneFailed(update: nil), "Download failed", NotificationDestination.queue),
        (.oneFailed(update: ModelCatalogue.summaryGemma), "Download failed", .model(ModelCatalogue.summaryGemma)),
        (.several(ready: ModelCatalogue.summaryModels, failed: 0, queueShows: false), "2 downloads ready", .models(.summaries)),
        (.several(ready: [ModelCatalogue.speakers, ModelCatalogue.summaryGemma], failed: 0, queueShows: false),
         "2 downloads ready", .models(.all)),
        (.several(ready: [ModelCatalogue.parakeetV3], failed: 1, queueShows: true), "1 finished · 1 failed", .queue),
        (.several(ready: [], failed: 2, queueShows: false), "2 downloads failed", .models(.all)),
    ])
    func downloadsAreCounted(_ notice: DownloadNotices.Notice, _ title: String, _ destination: NotificationDestination) {
        let alert = ModelAlert.downloads(notice)
        #expect(alert.title == title)
        #expect(alert.destination == destination)
    }

    // MARK: A tap

    @MainActor private final class Door { var access = RecordingStartAccess.loading }

    @Test func aTapWaitsForTheLockAndIsActedOnOnce() async {
        let door = Door()
        let routes = NotificationRoutes { door.access }
        routes.tapped(.queue)
        #expect(await routes.takeWhenClear(isCovered: { false }) == nil)
        door.access = .locked
        #expect(await routes.takeWhenClear(isCovered: { false }) == nil)
        door.access = .open
        #expect(routes.ready == .queue)
        #expect(await routes.takeWhenClear(isCovered: { false }) == .queue)
        #expect(await routes.takeWhenClear(isCovered: { false }) == nil)
    }

    @Test func aTapWaitsForWhatIsOpenToBeClosed() async {
        let routes = NotificationRoutes { .open }
        routes.tapped(.queue)
        var looks = 0
        #expect(await routes.takeWhenClear(isCovered: { looks += 1; return looks < 3 }, pause: {}) == .queue)
        // Clear before the page is looked up, and still clear after it.
        #expect(looks == 4)
        #expect(routes.ready == nil)

        routes.tapped(.library)
        #expect(await routes.takeWhenClear(isCovered: { true }, pause: { throw CancellationError() }) == nil)
        #expect(routes.ready == .library)
    }

    /// Looking up the page takes a while: a later tap, a sheet or an end of the wait counts.
    @Test func whatHappensWhileThePageIsLookedUpCounts() async {
        let routes = NotificationRoutes { .open }
        routes.tapped(.library)
        var asked: [NotificationDestination] = []
        #expect(await routes.takeWhenClear(resolved: { tap in
            asked.append(tap)
            if asked.count == 1 { routes.tapped(.queue) }
            return tap
        }, isCovered: { false }, pause: {}) == .queue)
        #expect(asked == [.library, .queue])

        routes.tapped(.library)
        var isCovered = false, pauses = 0
        #expect(await routes.takeWhenClear(resolved: { tap in
            if pauses == 0 { isCovered = true }
            return tap
        }, isCovered: { isCovered }, pause: { pauses += 1; isCovered = false }) == .library)
        #expect(pauses == 1)

        routes.tapped(.library)
        let wait = Task { await routes.takeWhenClear(resolved: { tap in
            withUnsafeCurrentTask { $0?.cancel() }
            return tap
        }, isCovered: { false }, pause: {}) }
        #expect(await wait.value == nil)
        #expect(routes.ready == .library)
    }

    @Observable final class Page {
        var hasSheet = false
        var hasAlert = false
    }

    private struct Deep: View {
        @Bindable var page: Page
        var body: some View {
            TabView {
                Tab("One", systemImage: "gearshape") {
                    NavigationStack {
                        Text(verbatim: "Page")
                            .sheet(isPresented: $page.hasSheet) { Text(verbatim: "Sheet") }
                            .alert(Text(verbatim: "Question"), isPresented: $page.hasAlert) {}
                    }
                }
            }
        }
    }

    /// As the app has them: a sheet or a question of a page deep in a tab.
    @Test(.oneAtATimeOnScreen, arguments: [true, false])
    func whatIsOpenOverAPageIsSeen(asASheet: Bool) async throws {
        let page = Page()
        let hosted = try Hosted(Deep(page: page))
        hosted.window.windowLevel = .normal
        // The app's own window: on a new simulator it has its first setup open.
        let others = hosted.window.windowScene?.windows.filter { $0 !== hosted.window && !$0.isHidden } ?? []
        for window in others { window.isHidden = true }
        defer { for window in others { window.isHidden = false } }
        #expect(await eventually { !NotificationRoutes.isSomethingOpen() })
        if asASheet { page.hasSheet = true } else { page.hasAlert = true }
        #expect(await eventually { NotificationRoutes.isSomethingOpen() })
        (page.hasSheet, page.hasAlert) = (false, false)
        #expect(await eventually(within: .seconds(3)) { !NotificationRoutes.isSomethingOpen() })
        withExtendedLifetime(hosted) {}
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
