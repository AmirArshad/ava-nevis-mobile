import AVCore
import SwiftUI

/// Pass the latest queue state separately. A failed retry can still have
/// an earlier transcript, and an early ending is independent of either.
struct RecordingRow: View {
    let recording: Recording
    var job: TranscriptionJobState? = nil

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
    }

    @ViewBuilder private var status: some View {
        if recording.audioOnly || recording.transcription.isAudioOnly {
            StatusLine(text: String(localized: "Audio only"), symbol: "waveform")
        } else {
            switch job ?? savedState {
            // Pending in the library, and no job in the queue.
            case nil: StatusLine(text: String(localized: "Not transcribed yet"), symbol: "text.bubble")
            case .waiting(let reason):
                switch reason {
                case .appNotActive: StatusLine(text: String(localized: "Transcription paused"), symbol: "pause.circle")
                case .needsModelSetup: StatusLine(text: String(localized: "Waiting for model setup"), symbol: "arrow.down.circle")
                case .queued: StatusLine(text: String(localized: "Waiting to transcribe"), symbol: "clock")
                case .deviceBusy: StatusLine(text: String(localized: "Waiting for device"), symbol: "clock")
                }
            case .preparing: StatusLine(text: String(localized: "Preparing to transcribe"), symbol: "hourglass")
            case .running(let fraction): FractionProgress(title: String(localized: "Transcribing"), fraction: fraction)
            case .completed:
                if recording.engineRun == nil { StatusLine(text: String(localized: "Transcript engine unknown"), tone: .warning) }
            case .failed(let code, let message):
                StatusLine(text: HistoryText.failure(code: code, message: message),
                           tone: code == HistoryText.replacementNotConfirmedCode ? .warning : .error)
            }
        }
    }

    private var savedState: TranscriptionJobState? {
        switch recording.transcription {
        case .pending: nil
        case .completed: .completed
        case .failed(let code, let message): .failed(code: code, message: message)
        }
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

private extension TranscriptionStatus {
    var isAudioOnly: Bool {
        if case .failed(let code, _) = self { return code == Self.audioOnlyCode }
        return false
    }
}

struct FractionProgress: View {
    let title: String
    let fraction: Double

    var body: some View {
        ProgressView(value: fraction) {
            Text("\(title) · \(fraction, format: .percent.precision(.fractionLength(0)))")
                .foregroundStyle(AvaTheme.secondary)
        }
        .tint(AvaTheme.accent)
        .accessibilityLabel(title)
        .accessibilityValue(fraction.formatted(.percent))
    }
}
