import AVCore
import SwiftUI

/// Pass the latest queue state separately. A failed retry can still have
/// an earlier transcript, and an early ending is independent of either.
struct RecordingRow: View {
    let recording: Recording
    var job: TranscriptionJobState? = nil
    /// A tap on the status line, where it leads on. `nil`: the line is only words.
    var act: ((RecordingStatus.Tap) -> Void)? = nil
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @Environment(AppPreferences.self) private var preferences: AppPreferences?

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(recording.title).font(AvaTheme.recordingName(recording.title)).foregroundStyle(AvaTheme.ink)
                RecordingFacts(recording: recording)
            }
            if let reason = recording.endReason?.earlyEndText {
                StatusLine(text: reason, tone: .warning)
            }
            status
            if let run = recording.engineRun {
                EngineBadge(name: run.engineLabel)
            }
        }
        // The sidebar otherwise limits dates to one line, even in a stacked row.
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .font(AvaTheme.metadata)
        .padding(.vertical, AvaTheme.small)
        .separatorFromEdge()
        .accessibilityElement(children: .combine)
        .accessibilityActions {
            if let act, let tap = line.tap { Button(line.text) { act(tap) } }
        }
    }

    private var line: RecordingStatus {
        .of(recording, job: job, setup: textSetup, preferences: preferences, device: HistoryText.device)
    }

    private var status: some View {
        RecordingStatusLine(status: line, act: act, isInRow: true)
    }
}

extension View {
    /// The line below a row starts at its edge. By itself it starts at the words of a label.
    func separatorFromEdge() -> some View { alignmentGuide(.listRowSeparatorLeading) { $0[.leading] } }
}

/// Date and length, the same in every list of recordings.
struct RecordingFacts: View {
    let recording: Recording

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { date; Spacer(minLength: 4); DurationText(seconds: recording.duration) }
            VStack(alignment: .leading) { date; DurationText(seconds: recording.duration) }
        }
        .foregroundStyle(AvaTheme.secondary)
    }

    private var date: some View {
        Text(recording.date, format: .dateTime.month().day().year().hour().minute())
    }
}

extension CaptureEndReason {
    /// "Ended early" and why, in words. `nil` after a normal Stop.
    var earlyEndText: String? {
        switch self {
        case .stopped: nil
        case .interruptionNotResumed: String(localized: "Ended early · Interrupted and not resumed")
        case .inputLost: String(localized: "Ended early · Microphone lost")
        case .storageFull: String(localized: "Ended early · Storage full")
        case .recoveredAfterInterruption: String(localized: "Ended early · Recovered after the app closed")
        }
    }
}
