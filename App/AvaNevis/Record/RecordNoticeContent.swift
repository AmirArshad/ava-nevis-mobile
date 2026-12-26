import AVCore

/// What a notice shows, and where. Pure, so that every result is covered by a test.
/// Import says its results with it too, see `ImportResult`.
struct RecordNoticeContent: Equatable {
    enum Place {
        /// A low banner in the room above the status, where it moves nothing: the audio is
        /// saved, and nothing has to be done.
        case banner
        /// A card above everything else: something is not saved, or cannot be done.
        case card
    }

    enum Action: Hashable { case openInHistory, recoverAudio, openSettings, dismiss }

    struct Outcome: Equatable {
        var text: String
        var tone: StatusLine.Tone
        var symbol: String?
    }

    var place: Place
    var tone: StatusLine.Tone
    var title: String
    /// Why. An ordinary save needs no reason.
    var detail: String?
    /// What became of the transcription, once that is known.
    var outcome: Outcome?
    var actions: [Action]
    /// The error itself, behind a tap.
    var technical: String?
}

extension RecordNoticeContent {
    init(_ notice: RecordNotice, device: String, canOpenHistory: Bool) {
        switch notice {
        case .problem(let problem):
            place = .card
            tone = .error
            title = problem.title
            detail = problem.detail
            technical = problem.technical
            actions = switch problem.remedy {
            case .recovery: [.recoverAudio, .dismiss]
            case .settings: [.openSettings, .dismiss]
            case .none: [.dismiss]
            }
        case .saved(let saved):
            place = .banner
            if saved.endReason == .stopped {
                tone = .success
                title = String(localized: "Recording saved")
            } else {
                tone = .warning
                title = String(localized: "Recording ended early and was saved")
                detail = RecordWording.endedEarly(saved.endReason, device: device)
            }
            outcome = saved.transcription.map { Outcome($0, device: device) }
            actions = canOpenHistory ? [.openInHistory, .dismiss] : [.dismiss]
        }
    }
}

extension RecordNoticeContent.Outcome {
    init(_ outcome: TranscriptionOutcome, device: String) {
        text = outcome.text(device: device)
        tone = switch outcome {
        case .notQueued: .warning
        case .queued(_, .failed): .error
        case .queued(_, .completed): .success
        default: .neutral
        }
        symbol = switch outcome {
        case .audioOnly: "waveform"
        case .queued(_, .waiting): "clock"
        case .queued(_, .preparing), .queued(_, .running): "hourglass"
        case .noSpeech: "text.bubble"
        default: nil
        }
    }
}
