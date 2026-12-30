import AVCore
import Foundation
import Testing
import UserNotifications
@testable import AvaNevis

@MainActor
@Suite struct NotificationTapsTests {
    private final class Log { var lines: [String] = [] }

    /// The system may put the app to sleep once it hears that the answer is done.
    @Test(arguments: [
        (UNNotificationDefaultActionIdentifier, true, ["tap", "done"]),
        (UNNotificationDefaultActionIdentifier, false, ["done"]),
        (UNNotificationDismissActionIdentifier, true, ["done"]),
    ])
    func theSystemHearsOnceAndAfterTheTap(_ action: String, _ isKnown: Bool, _ expected: [String]) async {
        let log = Log()
        let taps = NotificationTaps { _ in log.lines.append("tap") }
        taps.answer(action: action, file: isKnown ? ImportID() : nil) {
            #expect(Thread.isMainThread)
            MainActor.assumeIsolated { log.lines.append("done") }
        }
        #expect(await becomesTrue { log.lines.contains("done") })
        for _ in 0..<20 { await Task.yield() }
        #expect(log.lines == expected)
    }

    /// Reading the folder can hang. The system hears all the same, and by then the tap is kept.
    @Test func theTapIsKeptWhenTheSystemHears() async {
        let shelf = HangingShelf()
        let waiting = WaitingFilesModel(shelf: shelf)
        let id = ImportID()
        let taps = NotificationTaps { waiting.openTapped($0) }
        let log = Log()
        taps.answer(action: UNNotificationDefaultActionIdentifier, file: id) {
            MainActor.assumeIsolated { log.lines.append(waiting.tapped == id ? "kept" : "not kept") }
        }
        #expect(await becomesTrue { !log.lines.isEmpty })
        #expect(log.lines == ["kept"])
        #expect(await eventually { await shelf.isAsked })
        #expect(waiting.tapped == id)
        await shelf.release()
        #expect(await becomesTrue { waiting.tapped == nil })
    }
}

/// Empty, and says so only once released.
private actor HangingShelf: SharedFileShelf {
    private var held: CheckedContinuation<Void, Never>?
    private var isReleased = false
    var isAsked: Bool { held != nil }

    func release() {
        isReleased = true
        held?.resume()
        held = nil
    }
    func files() async -> [SharedFile] {
        if !isReleased { await withCheckedContinuation { held = $0 } }
        return []
    }
    func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func markShown(_ ids: Set<ImportID>) {}
    func remove(_ id: ImportID) {}
    func removeUnfinished() {}
}
