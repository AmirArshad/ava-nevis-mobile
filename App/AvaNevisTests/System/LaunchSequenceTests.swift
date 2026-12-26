import AVCore
import Testing
@testable import AvaNevis

@MainActor
@Suite struct LaunchSequenceTests {
    private final class Log { var steps: [String] = [] }

    @Test func theOrderKeepsRecordingsSafeAndRunsOnce() async {
        let log = Log()
        let launch = LaunchSequence()
        func step(_ name: String) -> @MainActor () async -> Void {
            { log.steps.append("\(name) \(launch.isReadyToRecord ? "ready" : "not ready")") }
        }
        let steps = LaunchSequence.Steps(
            startLibrary: step("library"), applyBackupChoice: step("backup"), settleCaptures: step("captures"),
            followRecorder: step("follow"), settleImports: step("imports"),
            purgeRecentlyDeleted: step("purge"), tidyModels: step("models"), resumeTranscriptions: step("transcriptions")
        )
        await launch.run(steps)
        // Every window calls it.
        await launch.run(steps)
        #expect(log.steps == [
            "library not ready", "backup not ready", "captures not ready", "follow not ready",
            "imports ready", "purge ready", "models ready", "transcriptions ready",
        ])
    }

    @Test func aFailingPurgeStopsNothing() async {
        let library = LibraryDouble()
        await library.set(purgeFailure: .writeFailed("No access"))
        let log = Log()
        let launch = LaunchSequence()
        await launch.run(LaunchSequence.Steps(
            startLibrary: {}, applyBackupChoice: {}, settleCaptures: {}, followRecorder: {}, settleImports: {},
            purgeRecentlyDeleted: {
                #expect(launch.isReadyToRecord)
                _ = try await library.purgeExpiredRecentlyDeleted()
            },
            tidyModels: { log.steps.append("models") }, resumeTranscriptions: { log.steps.append("transcriptions") }
        ))
        #expect(await library.purges == 1)
        #expect(launch.isReadyToRecord)
        #expect(log.steps == ["models", "transcriptions"])
    }
}
