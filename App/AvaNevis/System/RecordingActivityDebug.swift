#if DEBUG
import AVCore
import AVIntents
import ActivityKit
import UIKit

/// Shows the Live Activity with a made-up state, to look at its layout in a
/// simulator. No recorder, no microphone. Launch with `-LiveActivityFixture <name>`;
/// see `states` for the names. Add `-LiveActivityAlert YES` and leave the app within a few
/// seconds: an alert then opens the expanded island on iPhone, and on iPad the same banner
/// as on the Lock Screen. Not in release builds.
@MainActor
enum RecordingActivityDebug {
    static var isRequested: Bool { UserDefaults.standard.string(forKey: "LiveActivityFixture") != nil }

    static func showRequestedFixture() async {
        guard let name = UserDefaults.standard.string(forKey: "LiveActivityFixture"), let state = states[name] else { return }
        let sink = LiveActivitySink()
        for id in sink.openActivities() { await sink.end(id, with: nil, dismissal: .immediate) }
        do {
            let id = try sink.request(sessionID: CaptureSessionID(), startedAt: .now, state: state.outcome == nil ? state : live)
            if state.outcome != nil { await sink.end(id, with: state, dismissal: .system) }
            print("Live Activity fixture \(name): \(id)")
            if state.outcome == nil, UserDefaults.standard.bool(forKey: "LiveActivityAlert") { await alert(id, with: state) }
        } catch {
            print("Live Activity fixture \(name) failed: \(error)")
        }
    }

    private static func alert(_ id: String, with state: RecordingActivityState) async {
        // Without it the app may be suspended before the alert.
        let background = UIApplication.shared.beginBackgroundTask()
        try? await Task.sleep(for: .seconds(7))
        await sendAlert(state, to: id)
        UIApplication.shared.endBackgroundTask(background)
    }

    @concurrent private nonisolated static func sendAlert(_ state: RecordingActivityState, to id: String) async {
        let words = LocalizedStringResource(stringLiteral: "Fixture")
        await Activity<RecordingActivityAttributes>.activities.first { $0.id == id }?.update(
            ActivityContent(state: state, staleDate: state.staleDate),
            alertConfiguration: AlertConfiguration(title: words, body: words, sound: .default)
        )
    }

    private static let bars = [0.05, 0.2, 0.45, 0.8, 0.35, 0.1, 0.25, 0.6, 0.9, 0.5, 0.3, 0.15, 0.4, 0.7, 0.3, 0.1]
    private static var live: RecordingActivityState { state(.recording, arriving: true) }

    private static func state(
        _ phase: RecorderPhase, arriving: Bool = false, warning: RecorderWarning? = nil
    ) -> RecordingActivityState {
        RecordingActivityState(
            phase: phase, audioArriving: arriving, capturedDuration: 754, sentAt: .now, warning: warning,
            levels: arriving ? bars : []
        )
    }

    private static var states: [String: RecordingActivityState] {
        [
            "live": live,
            "storage": state(.recording, arriving: true, warning: .storageLow),
            "noAudio": state(.recording, warning: .noAudioArriving),
            "paused": state(.paused),
            "interrupted": state(.interrupted),
            "saving": state(.stopping),
            "saved": RecordingActivityState(outcome: .saved, duration: 754, at: .now),
            "kept": RecordingActivityState(outcome: .endedEarlyKept, duration: 754, at: .now),
            "cutOff": RecordingActivityState(outcome: .cutOff, duration: 0, at: .now),
        ]
    }
}
#endif
