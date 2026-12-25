import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct AppPreferencesTests {
    private func withDefaults(_ body: (UserDefaults, String) throws -> Void) rethrows {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    @Test func nothingIsChosenBeforeTheUserChooses() {
        withDefaults { defaults, _ in
            let fresh = AppPreferences(defaults: defaults)
            #expect(!fresh.firstLaunchDone && !fresh.recordingReminderSeen && !fresh.recordAudioOnly)
            #expect(!fresh.appLockEnabled && !fresh.allowCellularModelDownloads)
            #expect(fresh.includeRecordingsInDeviceBackup == nil)
            #expect(fresh.transcriptionEngine == nil && fresh.transcriptionLanguage == nil)
            #expect(fresh.transcriptionRequest == nil)
        }
    }

    @Test func everyChoiceSurvivesARelaunch() {
        withDefaults { defaults, _ in
            let first = AppPreferences(defaults: defaults)
            first.firstLaunchDone = true
            first.includeRecordingsInDeviceBackup = false
            first.recordingReminderSeen = true
            first.transcriptionEngine = .parakeetV3
            first.transcriptionLanguage = "fa"
            first.recordAudioOnly = true
            first.appLockEnabled = true
            first.allowCellularModelDownloads = true

            let second = AppPreferences(defaults: defaults)
            #expect(second.firstLaunchDone && second.recordingReminderSeen && second.recordAudioOnly)
            #expect(second.appLockEnabled && second.allowCellularModelDownloads)
            #expect(second.includeRecordingsInDeviceBackup == false)
            #expect(second.transcriptionEngine == .parakeetV3)
            #expect(second.transcriptionLanguage == "fa")

            second.includeRecordingsInDeviceBackup = nil
            second.transcriptionEngine = nil
            second.transcriptionLanguage = nil
            let third = AppPreferences(defaults: defaults)
            #expect(third.includeRecordingsInDeviceBackup == nil)
            #expect(third.transcriptionEngine == nil && third.transcriptionLanguage == nil)
        }
    }

    /// Another key after an update would turn the lock off without a word.
    @Test func theStoredNamesStayTheSame() {
        withDefaults { defaults, suite in
            defaults.set(true, forKey: "appLockEnabled")
            defaults.set(true, forKey: "firstLaunchDone")
            defaults.set(false, forKey: "includeRecordingsInDeviceBackup")
            let read = AppPreferences(defaults: defaults)
            #expect(read.appLockEnabled && read.firstLaunchDone)
            #expect(read.includeRecordingsInDeviceBackup == false)
        }
    }
}
