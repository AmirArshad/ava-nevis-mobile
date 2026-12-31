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

    enum Action: Hashable { case openInHistory, setUp, recoverAudio, openSettings, dismiss }

    var place: Place
    var tone: StatusLine.Tone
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

    /// Only what went wrong has one. A good or ordinary result is said by its words, and needs
    /// no tick beside the cross.
    var symbol: String? {
        switch tone {
        case .neutral, .success: nil
        case .warning, .error, .recording: tone.symbol
        }
    }

    /// Where a row leads.
    static var openHint: String { String(localized: "Open in Library") }
    static var setUpHint: String { String(localized: "Sets up transcription") }

    static func card(
        _ tone: StatusLine.Tone, title: String, detail: String, actions: [Action], technical: String? = nil
    ) -> RecordNoticeContent {
        RecordNoticeContent(
            place: .card, tone: tone, title: title, line: detail, detail: detail,
            spoken: "\(title) \(detail)", actions: actions, technical: technical
        )
    }

    /// - Parameters:
    ///   - caution: what was wrong with what was saved, short for the row and in full. It
    ///     comes before where the text stands.
    ///   - outcome: what the queue answered. `nil` while it is being found out.
    ///   - text: where the text stands now, in the words every page shares.
    static func saved(
        title: String, caution: (line: String, detail: String)? = nil, outcome: TranscriptionOutcome?, text: TextState?,
        device: String, canOpenHistory: Bool
    ) -> RecordNoticeContent {
        var status = text?.line(device: device)
        var said = status
        var failed = text == .failed || text == .downloadFailed
        // The reason why nothing was queued, or why it failed, is kept nowhere else.
        if case .notQueued(let reason) = outcome {
            status = String(localized: "Not transcribed. \(reason)")
            said = status
            failed = true
        } else if text == .failed, case .queued(_, .failed(_, let message?)) = outcome, !message.isEmpty {
            said = status.map { "\($0). \(message)" }
        }
        let needsSetup = text?.needsPerson == true
        var line = caution?.line ?? status
        // Both, where the row is the way to the set-up or the reason stands nowhere else.
        if let caution, let status, needsSetup || failed { line = "\(caution.line)\n\(status)" }
        let sentence = said.map { $0.hasSuffix(".") || $0.hasSuffix("…") ? $0 : "\($0)." }
        return RecordNoticeContent(
            place: .row,
            tone: caution != nil || failed ? .warning : .neutral,
            title: title,
            line: line,
            detail: caution?.detail,
            spoken: ["\(title).", caution?.detail, sentence].compactMap { $0 }.joined(separator: " "),
            actions: needsSetup ? [.setUp, .dismiss] : canOpenHistory ? [.openInHistory, .dismiss] : [.dismiss]
        )
    }
}

extension RecordNoticeContent {
    init(_ notice: RecordNotice, text: TextState? = nil, device: String, canOpenHistory: Bool) {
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
                caution: caution, outcome: saved.transcription, text: text, device: device, canOpenHistory: canOpenHistory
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
