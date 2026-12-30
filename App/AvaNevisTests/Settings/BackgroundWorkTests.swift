import Foundation
import Testing
@testable import AvaNevis

/// The switch in Settings for work after the app is left. What the queue does with it is tested there.
@MainActor
@Suite struct BackgroundWorkTests {
    @Test func itIsOnUntilThePersonTurnsItOff() throws {
        let suite = "BackgroundWorkTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AppPreferences(defaults: defaults).allowsBackgroundWork)
        AppPreferences(defaults: defaults).allowsBackgroundWork = false
        #expect(!AppPreferences(defaults: defaults).allowsBackgroundWork)
        AppPreferences(defaults: defaults).allowsBackgroundWork = true
        #expect(AppPreferences(defaults: defaults).allowsBackgroundWork)
    }

    @Test func theQueueHearsOfEveryMove() async throws {
        let suite = "BackgroundWorkTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults)
        var heard: [Bool] = []
        let following = Task { await preferences.followBackgroundWork { heard.append($0) } }
        defer { following.cancel() }
        #expect(await becomesTrue { heard == [true] })
        preferences.allowsBackgroundWork = false
        #expect(await becomesTrue { heard == [true, false] })
        preferences.allowsBackgroundWork = true
        #expect(await becomesTrue { heard == [true, false, true] })
    }
}
