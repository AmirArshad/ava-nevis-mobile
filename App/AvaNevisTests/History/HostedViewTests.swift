import AVCore
import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

/// Shows a view in a window of its own for as long as this lives.
@MainActor
private final class Hosted {
    let window: UIWindow

    init(_ view: some View) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
    }

    isolated deinit { window.isHidden = true }

    func first<Found: UIView>(_ type: Found.Type) -> Found? {
        func find(_ view: UIView) -> Found? { view as? Found ?? view.subviews.lazy.compactMap(find).first }
        return find(window)
    }
}

/// What the page around the view under test passes down.
@MainActor @Observable
private final class Page {
    var recording: RecordingID? = RecordingID("a")
    var position: TimeInterval?
}

@MainActor @Suite(.serialized) struct HostedViewTests {
    private struct Reader: View {
        let page: Page
        let player: PlayerModel
        let timeline: ReadingTimeline
        var body: some View {
            TranscriptReader(timeline: timeline, player: player, openAt: page.position) { EmptyView() }
        }
    }

    private struct Detail: View {
        let page: Page
        var body: some View {
            if let id = page.recording { RecordingDetail(id: id) }
        }
    }

    @Test func aSecondSearchHitInTheSameRecordingIsOpened() async throws {
        let page = Page()
        page.position = 10
        let player = PlayerModel { AudioPlayerEngine(decoder: CountingDecoder(frameCount: 1), recorder: RecorderDouble()) }
        let lines = [0.0, 10, 20].map { TranscriptSegment(start: $0, end: $0 + 5, text: "line") }
        let hosted = try Hosted(Reader(page: page, player: player, timeline: ReadingTimeline(segments: lines, gaps: [], markers: [])))
        #expect(await eventually { player.position == 10 })
        page.position = 20
        #expect(await eventually(within: .seconds(2)) { player.position == 20 })
        // A place the user went to since then is theirs until another hit is opened.
        player.seek(to: 3)
        page.position = nil
        try await Task.sleep(for: .milliseconds(100))
        #expect(player.position == 3)
        page.position = 20
        #expect(await eventually(within: .seconds(2)) { player.position == 20 })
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
        )
        let scene = try #require(hosted.window.windowScene)
        func cover() -> UIWindow? { scene.windows.first { $0 !== hosted.window && !$0.isHidden && $0.windowLevel > .alert } }
        #expect(script.dependencies.appLock.isLocked)
        #expect(await eventually { cover() != nil })
        await model.askDeleteAll()
        #expect(model.question == .deleteAll([DeletedRecordingID("entry-a")]))
        #expect(await eventually { hosted.window.rootViewController?.presentedViewController != nil })
        #expect(cover()?.isKeyWindow == true)
        #expect(cover()?.isOpaque == true)
    }

    @Test(arguments: [nil, "b"] as [String?])
    func aNameBeingEditedIsKeptWhenThePageGoesAway(next: String?) async throws {
        let library = LibraryDouble([sample("a", title: "Old"), sample("b", title: "Other")])
        let bench = RecordBench(library: library)
        let page = Page()
        let hosted = try Hosted(Detail(page: page).environment(bench.services))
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
