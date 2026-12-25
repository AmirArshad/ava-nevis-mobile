import ActivityKit
import AVCore
import SwiftUI
import WidgetKit

/// The running recording on the Lock Screen and in the Dynamic Island.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: context.state.isLive ? "record.circle.fill" : "pause.circle")
                    .foregroundStyle(context.state.isLive ? Color.red : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(RecordingActivityText.status(for: context.state))
                        .font(.headline)
                    RecordingActivityTimer(state: context.state)
                        .font(.title2.monospacedDigit())
                }
                Spacer()
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.isLive ? "record.circle.fill" : "pause.circle")
                        .foregroundStyle(context.state.isLive ? Color.red : Color.secondary)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(RecordingActivityText.status(for: context.state))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RecordingActivityTimer(state: context.state).monospacedDigit()
                }
            } compactLeading: {
                Image(systemName: context.state.isLive ? "record.circle.fill" : "pause.circle")
                    .foregroundStyle(context.state.isLive ? Color.red : Color.secondary)
            } compactTrailing: {
                RecordingActivityTimer(state: context.state).monospacedDigit()
            } minimal: {
                Image(systemName: context.state.isLive ? "record.circle.fill" : "pause.circle")
            }
        }
    }
}

/// Counts on only while audio is really arriving; otherwise shows the captured time, standing still.
struct RecordingActivityTimer: View {
    let state: RecordingActivityAttributes.ContentState

    var body: some View {
        if state.isLive {
            Text(timerInterval: state.timerStart...Date.distantFuture, countsDown: false)
        } else {
            Text(Duration.seconds(state.capturedDuration), format: .time(pattern: .hourMinuteSecond))
        }
    }
}

enum RecordingActivityText {
    static func status(for state: RecordingActivityAttributes.ContentState) -> LocalizedStringKey {
        switch state.phase {
        case .recording: state.audioArriving ? "Recording" : "No audio arriving"
        case .paused: "Paused"
        case .interrupted: "Interrupted"
        case .starting: "Starting"
        case .stopping: "Saving"
        case .cancelling: "Discarding"
        case .idle: "Not recording"
        }
    }
}
