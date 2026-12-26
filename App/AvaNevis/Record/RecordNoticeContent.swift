import AVCore

/// What a notice shows, and where. Pure, so that every result is covered by a test.
struct RecordNoticeContent: Equatable {
    enum Place {
        /// Below the status, without a box: an ordinary Stop needs nothing from the user.
        case inline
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
            let length = String(localized: "\(RecordWording.length(saved.duration)) of audio is on this \(device).")
            if saved.endReason == .stopped {
                place = .inline
                tone = .success
                title = String(localized: "Recording saved")
                detail = length
            } else {
                place = .card
                tone = .warning
                title = String(localized: "Recording ended early and was saved")
                detail = [RecordWording.endedEarly(saved.endReason, device: device), length].compactMap(\.self).joined(separator: " ")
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
