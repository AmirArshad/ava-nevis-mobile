import AVCore
import SwiftUI

/// The question about device backups in Library, asked once, after something was saved that
/// the answer is about. Pure.
enum BackupQuestion {
    /// Whether its notice stands above the list now.
    static func isDue(
        settled: Bool, answered: Bool, setupDone: Bool, hasRecording: Bool,
        isRecording: Bool, isRecovering: Bool, isSearching: Bool
    ) -> Bool {
        !settled && !answered && setupDone && hasRecording && !isRecording && !isRecovering && !isSearching
    }

    static var notice: RecordNoticeContent {
        let title = String(localized: "Device backup")
        let line = String(localized: "Recordings are included")
        return RecordNoticeContent(
            place: .row, tone: .neutral, title: title, line: line, spoken: "\(title). \(line).", actions: [.setUp]
        )
    }
}

/// The question itself. Closing it in any way settles it; only its two buttons answer it.
struct BackupQuestionSheet: View {
    let backup: BackupChoiceModel
    @Environment(\.dismiss) private var dismiss
    private let device = SettingsDependencies.deviceName

    var body: some View {
        NavigationStack {
            SetupPage {
                InfoCard(
                    title: String(localized: "Include recordings in device backup?"),
                    purpose: String(localized: "Backups can restore them if this \(device) is lost. With iCloud Backup on, they upload to iCloud.")
                ) {
                    Text("If excluded, they stay only on this \(device) and are lost with it.").foregroundStyle(AvaTheme.secondary)
                    VStack(spacing: AvaTheme.groupGap) {
                        Button("Include recordings") { choose(true) }.contentButton(.secondary, maxWidth: .infinity)
                        Button("Keep out of backups") { choose(false) }.contentButton(.secondary, maxWidth: .infinity)
                    }
                    if let problem = backup.problem { StatusLine(text: problem, tone: .error) }
                }
                .disabled(backup.isApplying)
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    Text(BackupWording.neverIncluded)
                    Text("Until you choose, backups include recordings.")
                }
                .font(.subheadline)
                .foregroundStyle(AvaTheme.secondary)
                Button("Decide later") { dismiss() }.contentButton(.quiet)
            }
            .navigationTitle("Device backup")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func choose(_ included: Bool) {
        // A problem is said here, so the sheet stays for it.
        Task { if await backup.choose(included), backup.problem == nil { dismiss() } }
    }
}
