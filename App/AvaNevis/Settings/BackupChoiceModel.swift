import SwiftUI

/// The answer to "Include recordings in this device's backup?".
@MainActor
@Observable
final class BackupChoiceModel: Identifiable {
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
    /// that did not reach the recordings. Returns whether it did. There can be a
    /// `problem` all the same: temporary files are never part of the choice.
    @discardableResult
    func choose(_ included: Bool) async -> Bool {
        guard !isApplying else { return false }
        isApplying = true
        defer { isApplying = false }
        do {
            try await backup.setIncludedInDeviceBackup(included)
            problem = nil
        } catch is TemporaryFilesNotExcluded {
            problem = String(localized: "Choice saved. Unfinished recordings and temporary files may still be in backups. Retries on next launch.")
        } catch {
            problem = String(localized: "Could not update backup setting. Nothing changed. Try again.")
            return false
        }
        preferences.includeRecordingsInDeviceBackup = included
        // Answered here or in Settings: Library has nothing left to ask.
        preferences.backupQuestionSettled = true
        return true
    }
}
