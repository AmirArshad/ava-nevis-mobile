import AVCore
import SwiftUI

/// The one line about a recording's text, as Library, the recording's page and the queue draw
/// it. The words are `TextState`'s; this adds how they look and what a tap does. Pure.
struct RecordingStatus: Hashable {
    enum Tap: Hashable, Identifiable {
        var id: Self { self }
        /// The download's consent page, also after it failed.
        case setUp(SpeechAsset, language: String?)
        /// How a download that runs or waits goes.
        case download(SpeechAsset, language: String?)
    }

    var state: TextState
    var text: String
    var tone = StatusLine.Tone.neutral
    var symbol: String
    var fraction: Double?
    var tap: Tap?

    /// - Parameters:
    ///   - failure: why it failed, when `state` is a failure.
    ///   - asset: what a tap would set up. `nil`: there is nothing to tap.
    @MainActor init(
        _ state: TextState, failure: (code: String, message: String?)? = nil, hasEngine: Bool = true,
        asset: SpeechAsset? = nil, language: String? = nil, device: String
    ) {
        self.state = state
        text = state.line(device: device)
        fraction = state.fraction
        symbol = switch state {
        case .audioOnly: "waveform"
        case .notStarted, .noSpeech: "text.bubble"
        case .chooseLanguage, .unsupported: "globe"
        case .checkingLanguage, .preparing, .transcribing: "hourglass"
        case .setUp, .downloading: "arrow.down.circle"
        case .checkingDownload: "checkmark.shield"
        case .downloadFailed, .failed: StatusLine.Tone.error.symbol
        case .waiting(.paused), .waiting(.leftApp), .waiting(.endedBySystem), .waiting(.lowPower): "pause.circle"
        case .waiting, .waitingForDownload: "clock"
        case .ready: "checkmark"
        }
        switch state {
        case .downloadFailed: tone = .error
        case .failed:
            tone = .error
            if let failure {
                // Where nothing broke and only an answer is missing.
                if failure.code == HistoryText.replacementNotConfirmedCode {
                    (tone, symbol) = (.warning, StatusLine.Tone.warning.symbol)
                    text = HistoryText.failure(code: failure.code, message: failure.message)
                } else if let message = failure.message {
                    text = message
                }
            }
        case .ready where !hasEngine:
            (tone, symbol) = (.warning, StatusLine.Tone.warning.symbol)
            text = String(localized: "Transcript engine unknown")
        default: break
        }
        guard let asset else { return }
        if state.isDownload {
            tap = .download(asset, language: language)
        } else if state.needsPerson, state != .chooseLanguage {
            tap = .setUp(asset, language: language)
        }
    }

    /// For a saved recording. Without `setup`, as in previews, only the job and what is saved count.
    @MainActor static func of(
        _ recording: Recording, job: TranscriptionJobState?, setup: TextSetup?, preferences: AppPreferences?, device: String
    ) -> RecordingStatus {
        let state = setup?.state(of: recording, job: job) ?? stored(recording, job: job, table: preferences?.table)
        let failure: (String, String?)? = if case .failed(let code, let message)? = job {
            (code, message)
        } else if case .failed(let code, let message) = recording.transcription {
            (code, message)
        } else {
            nil
        }
        let request = recording.transcriptionRequest
        return RecordingStatus(
            state, failure: failure, hasEngine: recording.engineRun != nil,
            asset: request.flatMap { preferences?.withEngine($0).asset },
            language: request?.language ?? preferences?.languages.usual, device: device
        )
    }

    private static func stored(_ recording: Recording, job: TranscriptionJobState?, table: EngineTable?) -> TextState {
        if recording.audioOnly { return .audioOnly }
        if let job { return TextState(job: job, wait: nil, download: nil) }
        switch recording.transcription {
        case .completed: return .ready
        case .failed(let code, _): return code == TranscriptionStatus.audioOnlyCode ? .audioOnly : .failed
        case .pending:
            if let request = recording.transcriptionRequest, request.engine == .unassigned,
               let language = request.language, table?.isUnsupported(language) == true {
                return .unsupported(language: language)
            }
            return .notStarted
        }
    }
}

private struct SpokenAsText: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text { content.accessibilityRepresentation { Text(verbatim: text) } } else { content }
    }
}

/// The line, with its bar while something can be measured. A button where a tap leads on.
struct RecordingStatusLine: View {
    let status: RecordingStatus
    var act: ((RecordingStatus.Tap) -> Void)?
    /// In a row that VoiceOver reads as one, the row itself has the action, under these words.
    var isInRow = false

    var body: some View {
        if let tap = status.tap, let act {
            Button { act(tap) } label: {
                content(isButton: true)
                    .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
                    .contentShape(.rect)
            }
            // Only this line: the rest of a list's row still opens the recording.
            .buttonStyle(.borderless)
            .modifier(SpokenAsText(text: isInRow ? status.text : nil))
        } else {
            content(isButton: false)
        }
    }

    private func content(isButton: Bool) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            if isButton, !status.state.isDownload {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    RowSymbol(name: status.symbol)
                    Text(verbatim: status.text).fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
                .foregroundStyle(status.tone == .error ? AvaTheme.ink : AvaTheme.accent)
            } else {
                StatusLine(text: status.text, tone: status.tone, symbol: status.symbol)
            }
            if let fraction = status.fraction {
                // The words say the number.
                ProgressView(value: fraction).tint(AvaTheme.accent).accessibilityHidden(true)
            }
        }
    }
}
