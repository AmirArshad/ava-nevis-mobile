import SwiftUI

/// Start-up work, once per process and in the order that keeps recordings safe.
/// Nothing in it opens a network connection, unless a model download is to go on that a person
/// began and nobody ended.
@MainActor
@Observable
final class LaunchSequence {
    struct Steps {
        /// First, so the recorder can ask the library which captures it already holds.
        var startLibrary: @MainActor () async -> Void
        /// At every launch: the system can reset the setting, and unfinished captures
        /// and transcription jobs must stay out of backups.
        var applyBackupChoice: @MainActor () async -> Void
        var settleCaptures: @MainActor () async -> Void
        /// The Live Activity and the alerts. Before a recording can be started from
        /// outside: what is shown now belongs to an earlier process.
        var followRecorder: @MainActor () async -> Void
        /// Removes what an import that was cut off left behind. It can wait for a recording:
        /// nothing else needs it but the next import.
        var settleImports: @MainActor () async -> Void
        /// Removes for good what is past its time in Recently Deleted. After everything
        /// a recording needs, and a failure stops nothing: the next check tries again.
        var purgeRecentlyDeleted: @MainActor () async throws -> Void
        var tidyModels: @MainActor () async -> Void
        /// Last. It may load a model, and that must not hold up a recording.
        var resumeTranscriptions: @MainActor () async -> Void
    }

    /// Everything a recording depends on has been started.
    private(set) var isReadyToRecord = false
    @ObservationIgnored private var hasRun = false

    func run(_ steps: Steps) async {
        guard !hasRun else { return }
        hasRun = true
        await steps.startLibrary()
        await steps.applyBackupChoice()
        await steps.settleCaptures()
        await steps.followRecorder()
        isReadyToRecord = true
        await steps.settleImports()
        try? await steps.purgeRecentlyDeleted()
        await steps.tidyModels()
        await steps.resumeTranscriptions()
    }
}
