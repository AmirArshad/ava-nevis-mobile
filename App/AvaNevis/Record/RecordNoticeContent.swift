import AVCore
import Foundation

/// What a notice shows and says. Pure, so that every result is covered by a test: the views
/// decide nothing. Import says its results with it too, see `ImportResult`.
struct RecordNoticeContent: Equatable {
    enum Place {
        /// One low row, which is the way to the recording: the audio is saved.
        case row
        /// A card: something is not saved, or cannot be done.
        case card
    }

    enum Action: Hashable { case openInHistory, recoverAudio, openSettings, dismiss }

    var place: Place
    var tone: StatusLine.Tone
    /// One, for the most important thing.
    var symbol: String
    var title: String
    /// The second line of a row, and what a card says below its title.
    var line: String?
    /// Why, in full, where there is a reason.
    var detail: String?
    /// What VoiceOver says for all of it, also what the row leaves out.
    var spoken: String
    var actions: [Action]
    /// The error itself, behind a tap.
    var technical: String?

    /// Where a row leads.
    static var openHint: String { String(localized: "Open in History") }

    static func card(
        _ tone: StatusLine.Tone, title: String, detail: String, actions: [Action], technical: String? = nil
    ) -> RecordNoticeContent {
        RecordNoticeContent(
            place: .card, tone: tone, symbol: tone.symbol, title: title, line: detail, detail: detail,
            spoken: "\(title) \(detail)", actions: actions, technical: technical
        )
    }

    /// - Parameter caution: what was wrong with what was saved, short for the row and in full.
    ///   It comes before what became of the transcription.
    static func saved(
        title: String, caution: (line: String, detail: String)? = nil, outcome: TranscriptionOutcome?,
        device: String, canOpenHistory: Bool
    ) -> RecordNoticeContent {
        let row = outcome.map { Row($0) }
        var line = caution?.line ?? row?.line
        // The reason why nothing was queued is kept nowhere else.
        if let caution, case .notQueued = outcome, let row { line = "\(caution.line)\n\(row.line)" }
        return RecordNoticeContent(
            place: .row,
            tone: caution != nil ? .warning : row?.tone ?? .success,
            symbol: caution != nil ? StatusLine.Tone.warning.symbol : row?.symbol ?? StatusLine.Tone.success.symbol,
            title: title,
            line: line,
            detail: caution?.detail,
            spoken: ["\(title).", caution?.detail, outcome?.text(device: device)].compactMap { $0 }.joined(separator: " "),
            actions: canOpenHistory ? [.openInHistory, .dismiss] : [.dismiss]
        )
    }

    /// What became of the transcription, in the few words of a row.
    private struct Row {
        var line: String
        var tone: StatusLine.Tone = .neutral
        var symbol: String

        init(_ outcome: TranscriptionOutcome) {
            switch outcome {
            case .audioOnly:
                (line, symbol) = (String(localized: "Audio only"), "waveform")
            case .noEngine:
                (line, symbol) = (String(localized: "Choose an engine to transcribe"), "gearshape")
            case .noSpeech:
                (line, symbol) = (String(localized: "No speech transcribed"), "text.bubble")
            case .notQueued(let reason):
                (line, symbol, tone) = (String(localized: "Not transcribed. \(reason)"), StatusLine.Tone.warning.symbol, .warning)
            case .queued(let engine, let state):
                switch state {
                case .waiting(.needsModelSetup):
                    (line, symbol) = (String(localized: "Set up \(engine) to transcribe"), "gearshape")
                case .waiting(.appNotActive):
                    (line, symbol) = (String(localized: "Transcription paused"), "pause.circle")
                case .waiting:
                    (line, symbol) = (String(localized: "Waiting to transcribe"), "clock")
                case .preparing, .running:
                    (line, symbol) = (String(localized: "Transcribing…"), "hourglass")
                case .completed:
                    (line, symbol, tone) = (String(localized: "Transcript ready"), StatusLine.Tone.success.symbol, .success)
                case .failed:
                    (line, symbol, tone) = (String(localized: "Transcription failed"), StatusLine.Tone.warning.symbol, .warning)
                }
            }
        }
    }
}

extension RecordNoticeContent {
    init(_ notice: RecordNotice, device: String, canOpenHistory: Bool) {
        switch notice {
        case .problem(let problem):
            let remedy: [Action] = switch problem.remedy {
            case .recovery: [.recoverAudio]
            case .settings: [.openSettings]
            case .none: []
            }
            self = .card(
                .error, title: problem.title, detail: problem.detail,
                actions: remedy + [.dismiss], technical: problem.technical
            )
        case .saved(let saved):
            let caution = Self.shortReason(saved.endReason).flatMap { short in
                RecordWording.endedEarly(saved.endReason, device: device).map { (line: short, detail: $0) }
            }
            self = .saved(
                title: caution == nil ? String(localized: "Recording saved") : String(localized: "Ended early, saved"),
                caution: caution, outcome: saved.transcription, device: device, canOpenHistory: canOpenHistory
            )
        }
    }

    /// For the row only. `RecordWording.endedEarly` has the sentences.
    private static func shortReason(_ reason: CaptureEndReason) -> String? {
        switch reason {
        case .stopped: nil
        case .interruptionNotResumed: String(localized: "Interrupted and couldn’t continue")
        case .inputLost: String(localized: "The microphone was lost")
        case .storageFull: String(localized: "Couldn’t write audio to storage")
        case .recoveredAfterInterruption: String(localized: "Cut off before you stopped it")
        }
    }
}
