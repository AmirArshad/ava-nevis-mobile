import AVCore
import AVIntents
import SwiftUI
import os

@main
struct AvaNevisApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        FirstFrame.begin()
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
                    .environment(live.imports)
                    .environment(live.waitingFiles)
                    .environment(live.services)
                    .environment(live.preferences)
                    .onAppear { FirstFrame.end() }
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
                    description: Text(verbatim: ErrorReason.text(error))
                )
                .onAppear { FirstFrame.end() }
            }
        }
        // What the system reports about background downloads is received here.
    }
}

/// The interval `launch.firstFrame`: from the first line of the app's own code to its
/// first screen, once per process.
@MainActor
enum FirstFrame {
    private static var interval: OSSignpostIntervalState?
    private(set) static var isMeasured = false

    static func begin() { interval = Signposts.begin("launch.firstFrame") }

    static func end() {
        guard let begun = interval else { return }
        interval = nil
        Signposts.end("launch.firstFrame", begun)
        isMeasured = true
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
    func mark() async -> MarkResult { .notMarked(.idle) }
}
