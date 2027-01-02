import AVCore
import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

/// Shows a view in a window of its own for as long as this lives.
@MainActor
final class Hosted {
    let window: UIWindow
    /// Another test's cover can still be in the scene.
    private let earlier: [UIWindow]

    /// The app lock's window over this one.
    var cover: UIWindow? {
        window.windowScene?.windows.first { other in
            other !== window && !other.isHidden && other.windowLevel > .alert && !earlier.contains { $0 === other }
        }
    }

    /// - Parameter takesFocus: `false` for a view that is only measured. Other suites run at
    ///   the same time, and one of them may need the focus.
    init(_ view: some View, takesFocus: Bool = true) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        earlier = scene.windows
        window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.rootViewController = UIHostingController(rootView: view)
        if takesFocus { window.makeKeyAndVisible() } else { window.isHidden = false }
    }

    /// What stands on top of everything else in this window.
    var alert: UIAlertController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top as? UIAlertController
    }

    isolated deinit { window.isHidden = true }

    func first<Found: UIView>(_ type: Found.Type) -> Found? {
        func find(_ view: UIView) -> Found? { view as? Found ?? view.subviews.lazy.compactMap(find).first }
        return find(window)
    }
}

/// Tests with a window take turns, also between suites: there is one screen, and a view that
/// another test's window covers may not be updated.
struct OneAtATimeOnScreen: SuiteTrait, TestTrait, TestScoping {
    let isRecursive = true

    private actor Turn {
        private var isTaken = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func take() async {
            guard isTaken else { return isTaken = true }
            await withCheckedContinuation { waiting.append($0) }
        }

        func pass() {
            if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() }
        }
    }
    private static let turn = Turn()

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        // Asked for the suite and for the test too.
        guard testCase != nil else { return try await function() }
        await Self.turn.take()
        do { try await function() } catch {
            await Self.turn.pass()
            throw error
        }
        await Self.turn.pass()
    }
}

extension Trait where Self == OneAtATimeOnScreen {
    static var oneAtATimeOnScreen: Self { Self() }
}

/// What the page around the view under test passes down.
@MainActor @Observable
private final class Page {
    var recording: RecordingID? = RecordingID("a")
    var position: TimeInterval?
    /// The position that the view was last drawn with.
    @ObservationIgnored var shown: TimeInterval?
}

@MainActor @Suite(.oneAtATimeOnScreen) struct HostedViewTests {
    private struct Reader: View {
        let page: Page
        let player: PlayerModel
        let timeline: ReadingTimeline
        var body: some View {
            TranscriptReader(timeline: timeline, player: player, openAt: page.position) { EmptyView() }
                .onChange(of: page.position, initial: true) { page.shown = page.position }
        }
    }

    private struct Detail: View {
        let page: Page
        var body: some View {
            if let id = page.recording { RecordingDetail(id: id) }
        }
    }

    /// The page makes its model when it appears, and that one has to know whom to ask about downloads.
    @Test func theQueuePageAsksAboutTheDownloadsOfItsJobs() async throws {
        var job = ScriptedWorkQueue.Scene.job(1, .transcription, .waiting(.turn))
        job.recordingID = RecordingID("a")
        let request = TranscriptionRequest(engine: .parakeetV3)
        let services = AppServices(
            recorder: RecorderDouble(), library: LibraryDouble([sample("a", request: request)]), transcription: TranscriptionDouble(),
            models: ScriptedModelStore(separate: [:]), audioDecoder: NoAudioDecoder(), directories: .temporary(),
            work: ScriptedWorkQueue(WorkSnapshot(jobs: [job]))
        )
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: "queue-page-\(UUID().uuidString)")!)
        let texts = TextSetup(services: services, preferences: preferences, speech: nil)
        // Otherwise the download would be followed without the page.
        #expect(!preferences.languages.downloads(preferences.table).contains { $0.asset == .parakeet })
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        let hosted = try Hosted(NavigationStack { QueuePage() }.environment(services).environment(texts).environment(preferences),
                                takesFocus: false)
        #expect(await eventually { texts.download(for: request) != nil })
        withExtendedLifetime(hosted) {}
    }

    @Test func aSecondSearchHitInTheSameRecordingIsOpened() async throws {
        let page = Page()
        page.position = 10
        let player = PlayerModel { AudioPlayerEngine(decoder: CountingDecoder(frameCount: 1), recorder: RecorderDouble()) }
        let lines = [0.0, 10, 20].map { TranscriptSegment(start: $0, end: $0 + 5, text: "line") }
        let hosted = try Hosted(Reader(page: page, player: player, timeline: ReadingTimeline(segments: lines, gaps: [], markers: [])))
        #expect(await eventually { player.position == 10 })
        page.position = 20
        #expect(await eventually { player.position == 20 })
        // A place the user went to since then is theirs until another hit is opened.
        player.seek(to: 3)
        page.position = nil
        // Not a fixed time: on a busy machine the view could miss that there was no hit in between.
        #expect(await eventually { page.shown == nil })
        #expect(player.position == 3)
        page.position = 20
        #expect(await eventually { player.position == 20 })
        withExtendedLifetime(hosted) {}
    }

    /// The sound went on while the phone was in a pocket. On the return the app is locked, and
    /// its cover has nothing to stop it with.
    @Test(arguments: [false, true]) func theLockSilencesThePlayer(excerpt: Bool) async throws {
        let output = OutputDouble()
        let player = PlayerModel {
            AudioPlayerEngine(decoder: CountingDecoder(frameCount: 20_000), recorder: RecorderDouble(), session: SessionDouble(),
                              tick: .milliseconds(5)) { output }
        }
        var now = ContinuousClock.now
        let script = SettingsScript { $0.appLockEnabled = true }
        let lock = AppLockController(preferences: script.preferences, authenticator: ScriptedAuthenticator(answers: [.success]), now: { now })
        let settings = SettingsDependencies(modelDetails: script.models, speech: script.speech, backup: script.backup,
                                            storage: script.storage, appLock: lock)
        await lock.unlock()
        let hosted = try Hosted(
            PlayerBar(player: player, markers: []).task { await player.run { URL(filePath: "/recording.opus") } }
                .environment(settings)
        )
        #expect(await eventually { player.isReady })
        player.togglePlayback()
        #expect(await eventually { player.isPlaying && output.isRunning })
        if excerpt { player.playExcerpt(2...4) }

        let window = NSObject()
        lock.windowEntered(ObjectIdentifier(window))
        lock.windowLeft(ObjectIdentifier(window))
        now += .seconds(60)
        // Listening with the phone locked goes on.
        try await Task.sleep(for: .milliseconds(100))
        #expect(output.isRunning)
        lock.windowEntered(ObjectIdentifier(window))
        #expect(lock.isLocked)
        #expect(await eventually { !output.isRunning && !player.isPlaying && !player.isPlayingExcerpt })
        withExtendedLifetime(hosted) {}
    }

    /// The lock's window stands above the list and above its question.
    @Test func theLockCoversRecentlyDeleted() async throws {
        let library = LibraryDouble()
        await library.set(entries: [deletedSample("a", title: "Private")])
        let bench = RecordBench(library: library)
        let script = SettingsScript { $0.appLockEnabled = true }
        let model = RecentlyDeletedModel(library: library, transcription: TranscriptionDouble())
        let hosted = try Hosted(
            NavigationStack { RecentlyDeletedScreen() }
                .recentlyDeletedQuestions(model)
                .appLock()
                .environment(bench.services)
                .environment(script.dependencies)
                .environment(NeedsAttentionModel(services: bench.services))
        )
        #expect(script.dependencies.appLock.isLocked)
        #expect(await eventually { hosted.cover != nil })
        await model.askDeleteAll()
        #expect(model.question == .deleteAll([DeletedRecordingID("entry-a")]))
        #expect(await eventually { hosted.window.rootViewController?.presentedViewController != nil })
        #expect(hosted.cover?.isKeyWindow == true)
        #expect(hosted.cover?.isOpaque == true)
    }

    /// The section, its question and its number are all below the lock's window.
    @Test func theLockCoversNeedsAttention() async throws {
        let bench = RecordBench(library: LibraryDouble())
        let capture = KeptCapture(id: .init(rawValue: "a"), condition: .cutOff, canRecover: true, location: "captures/a.capture")
        await bench.recorder.leave([capture])
        let script = SettingsScript { $0.appLockEnabled = true }
        let attention = NeedsAttentionModel(services: bench.services)
        let questions = AttentionQuestions()
        let hosted = try Hosted(
            TabView { Tab("Library", systemImage: AppTab.librarySymbol) { HistoryScreen() }.badge(attention.count) }
                .attentionQuestions(questions, model: attention)
                .appLock()
                .environment(bench.services)
                .environment(bench.preferences)
                .environment(script.dependencies)
                .environment(attention)
        )
        #expect(await eventually { attention.count == 1 && hosted.cover != nil })
        questions.deleting = capture
        #expect(await eventually { hosted.window.rootViewController?.presentedViewController != nil })
        #expect(hosted.cover?.isKeyWindow == true)
        #expect(hosted.cover?.isOpaque == true)
        #expect(hosted.cover?.accessibilityViewIsModal == true)
        #expect(hosted.cover?.frame == hosted.window.frame)
    }

    /// A summary and its question are below the lock's window, and nothing is said meanwhile.
    @Test func theLockCoversTheSummary() async throws {
        let bench = RecordBench(library: LibraryDouble([sample("a")]))
        let script = SettingsScript { $0.appLockEnabled = true }
        let summaries = SummaryFixture(.summary, deviceModel: "iPhone18,2", deviceName: "iPhone")
        let services = AppServices(
            recorder: bench.recorder, library: bench.services.library, transcription: TranscriptionDouble(), models: UnusedModels(),
            audioDecoder: NoAudioDecoder(), directories: bench.services.directories, summaries: summaries, summaryService: summaries
        )
        let spoken = RecordBench.Spoken()
        let model = RecordingSummaryModel(id: RecordingID("a"), services: services) { spoken.texts.append($0) }
        model.isLocked = { script.dependencies.appLock.isLocked }
        let hosted = try Hosted(
            SummaryPage(model: model, player: PlayerModel(services: services)) {}
                .task { await model.run() }
                .summaryQuestions(model)
                .appLock()
                .environment(services)
                .environment(script.dependencies)
        )
        #expect(await eventually { model.shown != nil && hosted.cover != nil })
        model.question = try .delete(#require(model.shown))
        #expect(await eventually { hosted.window.rootViewController?.presentedViewController != nil })
        #expect(hosted.cover?.isKeyWindow == true && hosted.cover?.isOpaque == true)
        #expect(hosted.cover?.frame == hosted.window.frame)
        model.cancel()
        #expect(spoken.texts.isEmpty)
    }

    @Test(arguments: [nil, "b"] as [String?])
    func aNameBeingEditedIsKeptWhenThePageGoesAway(next: String?) async throws {
        let library = LibraryDouble([sample("a", title: "Old"), sample("b", title: "Other")])
        let bench = RecordBench(library: library)
        let page = Page()
        let hosted = try Hosted(Detail(page: page).environment(bench.services).environment(bench.preferences))
        #expect(await eventually { hosted.first(UITextView.self)?.text == "Old" })
        let field = try #require(hosted.first(UITextView.self))
        #expect(field.becomeFirstResponder())
        field.selectedRange = NSRange(location: 3, length: 0)
        field.insertText(" name")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await library.calls.isEmpty)
        page.recording = next.map { RecordingID($0) }
        #expect(await eventually(within: .seconds(3)) { await library.items[0].title == "Old name" })
        #expect(await library.items[1].title == "Other")
    }
}
