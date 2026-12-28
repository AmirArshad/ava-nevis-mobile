import Foundation
import Testing
import UIKit
@testable import AvaNevis

@MainActor
@Suite struct MemoryWarningTests {
    private actor Handler: MemoryPressureHandling {
        private(set) var warnings = 0
        func handleMemoryPressure() { warnings += 1 }
    }

    @Test func theSystemsWarningReachesTheTranscription() async {
        let center = NotificationCenter()
        let handler = Handler()
        var warnings: MemoryWarnings? = MemoryWarnings(center: center, handlers: [handler])
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await becomesTrue { await handler.warnings == 1 })
        withExtendedLifetime(warnings) {}

        warnings = nil
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await handler.warnings == 1)
    }

    /// The transcription can take long to give its model back; the library must not wait for it,
    /// nor the other way round.
    @Test func everyoneIsToldAndNobodyWaitsForAnother() async {
        let center = NotificationCenter()
        let first = Stuck(), second = Stuck()
        let warnings = MemoryWarnings(center: center, handlers: [first, second])
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await becomesTrue { await first.isWaiting })
        #expect(await becomesTrue { await second.isWaiting })
        await first.release()
        await second.release()
        withExtendedLifetime(warnings) {}
    }

    /// Does not return until it is let go.
    private actor Stuck: MemoryPressureHandling {
        private var held: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { held != nil }
        func handleMemoryPressure() async { await withCheckedContinuation { held = $0 } }
        func release() {
            held?.resume()
            held = nil
        }
    }
}
