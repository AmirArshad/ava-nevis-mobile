import AVCore
import AVIntents
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The open recording on the Lock Screen and in the Dynamic Island.
///
/// What is said, and when something may look live, is decided in
/// `RecordingActivityDisplay`, where it is tested. These views only lay it out.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            RecordingBanner(display: RecordingActivityDisplay(context.state, isStale: context.isStale))
                .activityBackgroundTint(Color(.surface1))
                .activitySystemActionForegroundColor(Color(.textPrimary))
        } dynamicIsland: { context in
            let display = RecordingActivityDisplay(context.state, isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    StatusSymbol(display: display)
                        .font(.title2)
                        .accessibilityHidden(true)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ActivityTimer(display: display)
                        .font(.title3.weight(.medium))
                        .frame(maxWidth: 84, alignment: .trailing)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    StatusWords(display: display)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 12) {
                        if display.isLive { LevelBars(levels: display.levels).frame(height: 28) }
                        ActivityControls(display: display, fillsWidth: !display.isLive)
                    }
                }
            } compactLeading: {
                StatusSymbol(display: display)
                    .accessibilityLabel(Text(display.title))
            } compactTrailing: {
                if display.timer == .none {
                    Image(systemName: "arrow.up.forward.app")
                        .foregroundStyle(Color(.textSecondary))
                        .accessibilityLabel(Text(display.detail ?? display.title))
                } else {
                    ActivityTimer(display: display)
                        .font(.callout.weight(.medium))
                        .frame(maxWidth: 58, alignment: .trailing)
                }
            } minimal: {
                StatusSymbol(display: display)
                    .accessibilityLabel(Text(display.title))
            }
            .keylineTint(display.tone.color)
        }
    }
}

/// The Lock Screen, and with it StandBy, the banner on devices without a Dynamic
/// Island, and the Mac.
struct RecordingBanner: View {
    let display: RecordingActivityDisplay
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusSymbol(display: display).font(.headline).accessibilityHidden(true)
                StatusWords(display: display)
                Spacer(minLength: 8)
                ActivityTimer(display: display)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(Color(.textPrimary))
                    .frame(maxWidth: 110, alignment: .trailing)
            }
            if display.isLive || !display.controls.isEmpty {
                HStack(spacing: 12) {
                    // The words and the buttons matter more than the level when the text
                    // is very large.
                    if display.isLive, !typeSize.isAccessibilitySize {
                        LevelBars(levels: display.levels).frame(height: 32)
                    }
                    ActivityControls(
                        display: display, fillsWidth: !display.isLive || typeSize.isAccessibilitySize
                    )
                }
            }
        }
        .padding(16)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// Never the only signal: words stand beside it, or VoiceOver says them.
private struct StatusSymbol: View {
    let display: RecordingActivityDisplay

    var body: some View {
        Image(systemName: display.symbol)
            .foregroundStyle(display.tone.color)
    }
}

private struct StatusWords: View {
    let display: RecordingActivityDisplay
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The system cuts off what is taller than 160 points, and at the bottom are the
    /// buttons. With large text Stop is worth more than the second line, which
    /// VoiceOver still reads.
    private var isTight: Bool { typeSize >= .xxLarge && !display.controls.isEmpty }
    private var longNotice: Bool { typeSize.isAccessibilitySize && display.controls.isEmpty && display.detail != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(display.title)
                .font(longNotice ? .subheadline.bold() : .headline)
                .foregroundStyle(Color(.textPrimary))
            if let detail = display.detail, !isTight {
                Text(detail)
                    .font(longNotice ? .footnote : .subheadline)
                    .foregroundStyle(Color(.textSecondary))
            }
        }
        .lineLimit(isTight ? 1 : 2)
        .minimumScaleFactor(isTight || longNotice ? 0.6 : 0.8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.detail.map { Text("\(Text(display.title)). \(Text($0))") } ?? Text(display.title))
    }
}

/// Counts on only while audio is really arriving; otherwise the captured time stands still.
private struct ActivityTimer: View {
    let display: RecordingActivityDisplay

    var body: some View {
        Group {
            switch display.timer {
            case .running(let range): Text(timerInterval: range, countsDown: false)
            case .still(let seconds): Text(verbatim: Self.clock(seconds))
            case .none: EmptyView()
            }
        }
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .foregroundStyle(display.isLive ? Color(.textPrimary) : Color(.textSecondary))
        .accessibilityLabel("Elapsed time")
        .accessibilityValue(accessibilityValue)
    }

    /// The system's own format, so that the text does not jump when the timer stops.
    private static func clock(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds.rounded(.down)))
            .formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    private var accessibilityValue: Text {
        switch display.timer {
        case .running(let range): Text(timerInterval: range, countsDown: false)
        case .still(let seconds):
            Text(Duration.seconds(max(0, seconds.rounded(.down))), format: .units(allowed: [.hours, .minutes, .seconds], width: .wide))
        case .none: Text(verbatim: "")
        }
    }
}

/// The level of the last few seconds, from real readings. Nothing in it moves by
/// itself, so there is nothing to reduce for Reduce Motion.
private struct LevelBars: View {
    let levels: [Double]
    @Environment(\.isLuminanceReduced) private var isDimmed

    var body: some View {
        GeometryReader { space in
            let step = space.size.width / CGFloat(LevelHistory.barCount)
            HStack(spacing: 0) {
                // Newest at the right edge, as on the Record screen.
                ForEach(0..<LevelHistory.barCount, id: \.self) { place in
                    let index = place - (LevelHistory.barCount - levels.count)
                    let level = levels.indices.contains(index) ? levels[index] : 0
                    Capsule()
                        .fill(level > 0 ? Color(.accent) : Color(.accentDeep))
                        .frame(width: min(5, step * 0.55), height: max(2, space.size.height * level.squareRoot()))
                        .frame(width: step)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .opacity(isDimmed ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue(levels.contains { $0 > 0 } ? Text("Audio arriving") : Text("Silent"))
    }
}

private struct ActivityControls: View {
    let display: RecordingActivityDisplay
    let fillsWidth: Bool

    var body: some View {
        ForEach(display.controls, id: \.self) { control in
            switch control {
            case .pause:
                Button(intent: PauseRecordingIntent()) { label("Pause", "pause.fill") }
                    .tint(Color(.textPrimary))
                    .accessibilityLabel("Pause recording")
            case .resume:
                Button(intent: ResumeRecordingIntent()) { label("Resume", "play.fill") }
                    .tint(Color(.textPrimary))
                    .accessibilityLabel("Resume recording")
            case .stop:
                Button(intent: StopRecordingIntent()) { label("Stop", "stop.fill") }
                    .tint(Color(.recording))
                    .accessibilityLabel("Stop and save recording")
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }

    private func label(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        // The red symbol identifies Stop. Small red type on the tinted button
        // is too faint in dark appearance.
        Label {
            Text(title).foregroundStyle(Color(.textPrimary))
        } icon: {
            Image(systemName: symbol)
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 30)
    }
}

extension RecordingActivityDisplay.Tone {
    fileprivate var color: Color {
        switch self {
        case .recording: Color(.recording)
        case .neutral: Color(.textSecondary)
        case .warning: Color(.warning)
        case .success: Color(.success)
        }
    }
}

#if DEBUG
private let previewStates: [RecordingActivityState] = [
    RecordingActivityState(
        phase: .recording, audioArriving: true, capturedDuration: 754, sentAt: .now,
        levels: [0.05, 0.2, 0.45, 0.8, 0.35, 0.1, 0.25, 0.6, 0.9, 0.5, 0.3, 0.15, 0.4, 0.7, 0.3, 0.1]
    ),
    RecordingActivityState(phase: .recording, audioArriving: false, capturedDuration: 754, sentAt: .now),
    RecordingActivityState(phase: .paused, audioArriving: false, capturedDuration: 754, sentAt: .now),
    RecordingActivityState(phase: .interrupted, audioArriving: false, capturedDuration: 754, sentAt: .now),
    RecordingActivityState(phase: .stopping, audioArriving: false, capturedDuration: 754, sentAt: .now),
    RecordingActivityState(outcome: .saved, duration: 754, at: .now),
    RecordingActivityState(outcome: .endedEarlyKept, duration: 754, at: .now),
]

#Preview("Lock Screen", as: .content, using: RecordingActivityAttributes(sessionID: "preview", startedAt: .now)) {
    RecordingLiveActivity()
} contentStates: {
    previewStates[0]; previewStates[1]; previewStates[2]; previewStates[3]; previewStates[4]; previewStates[5]; previewStates[6]
}

#Preview("Island", as: .dynamicIsland(.expanded), using: RecordingActivityAttributes(sessionID: "preview", startedAt: .now)) {
    RecordingLiveActivity()
} contentStates: {
    previewStates[0]; previewStates[1]; previewStates[2]
}
#endif
