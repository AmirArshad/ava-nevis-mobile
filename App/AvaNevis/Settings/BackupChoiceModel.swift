import SwiftUI

/// The answer to "Include recordings in this device's backup?".
@MainActor
@Observable
final class BackupChoiceModel {
    private let backup: any BackupSettingApplying
    private let preferences: AppPreferences
    private(set) var isApplying = false
    private(set) var problem: String?

    init(backup: any BackupSettingApplying, preferences: AppPreferences) {
        self.backup = backup
        self.preferences = preferences
    }

    /// Without an answer iOS backs the app's data up, so that is what is shown.
    var isIncluded: Bool { preferences.includeRecordingsInDeviceBackup ?? true }
    var isAnswered: Bool { preferences.includeRecordingsInDeviceBackup != nil }

    /// Applies first and remembers after, so the screen never claims a choice
    /// that did not reach the files. Returns whether it did.
    @discardableResult
    func choose(_ included: Bool) async -> Bool {
        guard !isApplying else { return false }
        isApplying = true
        defer { isApplying = false }
        do {
            try await backup.setIncludedInDeviceBackup(included)
            preferences.includeRecordingsInDeviceBackup = included
            problem = nil
            return true
        } catch {
            problem = String(localized: "The backup choice could not be applied. Nothing was changed. Try again.")
            return false
        }
    }
}
