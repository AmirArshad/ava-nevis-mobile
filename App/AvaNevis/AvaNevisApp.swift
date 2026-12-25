import AVCore
import AVIntents
import SwiftUI

@main
struct AvaNevisApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // iOS can start the app in the background only to run an intent, before
        // any window exists. The intents must find their actions by then.
        switch LiveServices.shared {
        case .success(let live): RecordingCommands.register(live.recordingActions)
        case .failure: RecordingCommands.register(UnavailableRecordingActions())
        }
    }

    var body: some Scene {
        WindowGroup {
            switch LiveServices.shared {
            case .success(let live):
                RootView()
                    .appLock()
                    .environment(live.settings)
                    .environment(live.startRequests)
                    .environment(live.needsAttention)
                    .environment(live.services)
                    .environment(live.preferences)
                    .task {
                        await live.launch()
                        #if DEBUG
                        if RecordingActivityDebug.isRequested { await RecordingActivityDebug.showRequestedFixture() }
                        #endif
                    }
                    .onChange(of: scenePhase, initial: true) { _, phase in
                        Task { await live.sceneBecameActive(phase == .active) }
                    }
            case .failure(let error):
                // The app's own folders could not be opened. Nothing can be
                // recorded safely, so say so and show nothing else.
                ContentUnavailableView(
                    "AvaNevis cannot open its storage",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(error.localizedDescription)
                )
            }
        }
    }
}

/// Answers the intents when the app could not open its storage: nothing is
/// recording and nothing can be started.
private struct UnavailableRecordingActions: AVIntents.RecordingActions {
    func status() async -> RecorderStatus { .idle }
    func requestStart(audioOnly: Bool?) async -> RecordingStartOutcome { .notShown }
    func stop() async throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func pause() async throws(RecorderError) { throw .invalidState(.idle) }
    func resume() async throws(RecorderError) { throw .invalidState(.idle) }
    func mark() async -> TimeInterval? { nil }
}
