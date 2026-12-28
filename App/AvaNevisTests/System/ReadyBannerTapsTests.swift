import AVCore
import Foundation
import Testing
import UserNotifications
@testable import AvaNevis

@MainActor
@Suite struct ReadyBannerTapsTests {
    private final class Log { var lines: [String] = [] }

    /// The system may put the app to sleep once it hears that the answer is done.
    @Test(arguments: [
        (UNNotificationDefaultActionIdentifier, true, ["tap", "done"]),
        (UNNotificationDefaultActionIdentifier, false, ["done"]),
        (UNNotificationDismissActionIdentifier, true, ["done"]),
    ])
    func theSystemHearsOnceAndAfterTheTap(_ action: String, _ isKnown: Bool, _ expected: [String]) async {
        let log = Log()
        let taps = ReadyBannerTaps { _ in log.lines.append("tap") }
        taps.answer(action: action, file: isKnown ? ImportID() : nil) {
            #expect(Thread.isMainThread)
            MainActor.assumeIsolated { log.lines.append("done") }
        }
        #expect(await becomesTrue { log.lines.contains("done") })
        for _ in 0..<20 { await Task.yield() }
        #expect(log.lines == expected)
    }
}
