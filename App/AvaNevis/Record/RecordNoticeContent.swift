import AVCore

/// What a notice shows, and where. Pure, so that every result is covered by a test.
struct RecordNoticeContent: Equatable {
    enum Place {
        /// A low banner in the room above the status: an ordinary Stop needs nothing from
        /// the user, and moves nothing.
        case banner
        /// A card above everything else.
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
    var detail: String
    /// What became of the transcription, once that is known.
    var outcome: Outcome?
    var actions: [Action]

    init(_ notice: RecordNotice, device: String, canOpenHistory: Bool) {
        switch notice {
        case .problem(let problem):
            place = .card
            tone = .error
            title = problem.title
            detail = problem.detail
            actions = switch problem.remedy {
            case .recovery: [.recoverAudio, .dismiss]
            case .settings: [.openSettings, .dismiss]
            case .none: [.dismiss]
            }
        case .saved(let saved):
            let length = RecordWording.length(saved.duration)
            if saved.endReason == .stopped {
                place = .banner
                tone = .success
                title = String(localized: "Recording saved")
                detail = String(localized: "\(length) on this \(device).")
            } else {
                place = .card
                tone = .warning
                title = String(localized: "Recording ended early and was saved")
                let kept = String(localized: "\(length) of audio is on this \(device).")
                detail = [RecordWording.endedEarly(saved.endReason, device: device), kept].compactMap(\.self).joined(separator: " ")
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
        default: nil
        }
    }
}
