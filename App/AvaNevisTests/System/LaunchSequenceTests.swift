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
            followRecorder: step("follow"), tidyModels: step("models"), resumeTranscriptions: step("transcriptions")
        )
        await launch.run(steps)
        // Every window calls it.
        await launch.run(steps)
        #expect(log.steps == [
            "library not ready", "backup not ready", "captures not ready", "follow not ready",
            "models ready", "transcriptions ready",
        ])
    }
}
