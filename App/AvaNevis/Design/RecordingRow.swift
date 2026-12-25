import AVCore
import SwiftUI

/// Pass the latest queue state separately. A failed retry can still have
/// an earlier transcript, and an early ending is independent of either.
struct RecordingRow: View {
    let recording: Recording
    var job: TranscriptionJobState? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Text(recording.title).font(.headline).foregroundStyle(AvaTheme.ink)
            ViewThatFits(in: .horizontal) {
                HStack { date; Spacer(minLength: 4); DurationText(seconds: recording.duration) }
                VStack(alignment: .leading) { date; DurationText(seconds: recording.duration) }
            }
            .foregroundStyle(AvaTheme.secondary)
            if let reason = recording.endReason, reason != .stopped {
                StatusLine(text: "Ended early", tone: .warning)
            }
            status
            if let run = recording.engineRun {
                EngineBadge(name: run.engineLabel)
            }
        }
        .font(AvaTheme.metadata)
        .padding(.vertical, AvaTheme.gap)
        .accessibilityElement(children: .combine)
    }

    private var date: some View {
        Text(recording.date, format: .dateTime.month().day().year().hour().minute())
    }

    @ViewBuilder private var status: some View {
        if recording.audioOnly || recording.transcription.isAudioOnly {
            StatusLine(text: "Audio only", symbol: "waveform")
        } else {
            switch job ?? savedState {
            case .waiting(let reason):
                switch reason {
                case .appNotActive: StatusLine(text: "Transcription paused", symbol: "pause.circle")
                case .needsModelSetup: StatusLine(text: "Waiting for model setup", symbol: "arrow.down.circle")
                case .queued: StatusLine(text: "Waiting to transcribe", symbol: "clock")
                case .deviceBusy: StatusLine(text: "Waiting for device", symbol: "clock")
                }
            case .preparing: StatusLine(text: "Preparing to transcribe", symbol: "hourglass")
            case .running(let fraction): FractionProgress(title: "Transcribing", fraction: fraction)
            case .completed:
                if recording.engineRun == nil { StatusLine(text: "Transcript engine unknown", tone: .warning) }
            case .failed(_, let message):
                StatusLine(text: message ?? "Transcription failed", tone: .error)
            }
        }
    }

    private var savedState: TranscriptionJobState {
        switch recording.transcription {
        case .pending: .waiting(.queued)
        case .completed: .completed
        case .failed(let code, let message): .failed(code: code, message: message)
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
