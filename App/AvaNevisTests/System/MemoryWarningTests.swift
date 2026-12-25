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
        var warnings: MemoryWarnings? = MemoryWarnings(center: center, handler: handler)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await becomesTrue { await handler.warnings == 1 })
        withExtendedLifetime(warnings) {}

        warnings = nil
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await handler.warnings == 1)
    }
}
