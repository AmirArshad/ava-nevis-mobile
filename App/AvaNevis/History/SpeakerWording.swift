import AVCore
import Foundation

/// The words around speakers.
@MainActor
enum SpeakerWording {
    /// Which engine found them, and that it can be wrong.
    static func source(_ result: RecordingSpeakers.Result?) -> String {
        let caution = String(localized: "Speakers can be mixed up.")
        guard let result else { return caution }
        let source = switch (SpeakerEngineName.label(result.model), SpeakerEngineName.isOwn(result.model)) {
        case (let engine?, true): String(localized: "Speakers found by \(engine).")
        case (let engine?, false): String(localized: "Speakers found by \(engine) on your computer.")
        case (nil, _): String(localized: "Speakers found on your computer.")
        }
        return source + " " + caution
    }

    /// Where as many were found as the model can tell apart.
    static func limitNote(_ result: RecordingSpeakers.Result?) -> String? {
        guard let result, let limit = SpeakerEngineName.mostSpeakers(result.model), result.speakerCount >= limit else { return nil }
        return String(localized: "This model can tell up to \(limit) speakers apart. Some voices may share a label.")
    }

    static func found(_ count: Int) -> String {
        switch count {
        case 0: String(localized: "No speakers found")
        case 1: String(localized: "One speaker found")
        default: String(localized: "\(count) speakers found")
        }
    }

    static func failure(_ failure: SpeakerFailure) -> String {
        switch failure {
        case .noTranscript: String(localized: "This recording has no transcript.")
        case .transcriptChanged: String(localized: "The transcript or speaker names changed while finding speakers.")
        case .notLabelable: String(localized: "Speakers can’t be added to this transcript. It has no timestamps or uses a different format.")
        case .engine(let reason), .storage(let reason): reason
        }
    }

    static func waiting(_ reason: SpeakerWaitReason) -> String {
        switch reason {
        case .transcript: QueueWording.waiting(.needs(.transcription), isNext: false, device: HistoryText.device)
        case .needsSetup: QueueWording.waiting(.needsModel(nil), isNext: false, device: HistoryText.device)
        case .deviceTooHot: QueueWording.waiting(.tooHot, isNext: false, device: HistoryText.device)
        case .lowMemory: QueueWording.waiting(.lowMemory, isNext: false, device: HistoryText.device)
        case .paused: QueueWording.waiting(.paused, isNext: false, device: HistoryText.device)
        case .transcription: String(localized: "Waiting for another transcription")
        case .summary: String(localized: "Waiting for a summary")
        case .speakers: String(localized: "Waiting for speakers on another recording")
        case .recording: String(localized: "Waiting for the recording to finish")
        case .appNotActive: String(localized: "Finding speakers paused")
        }
    }

    /// What becomes of names when speakers are looked for again.
    static func namesMessage(_ handwork: TranscriptHandwork) -> String {
        String(localized: "Speaker names won’t be carried over: \(HistoryText.list(handwork.speakerNames)).") + "\n\n"
            + String(localized: "You can keep the current transcript as an older version. Replacing deletes it and these names permanently.")
    }

    static func message(for error: any Error) -> String {
        switch error {
        case SpeakerSaveError.transcriptChanged: String(localized: "The transcript has changed. Try again.")
        case SpeakerSaveError.noSuchSpeaker: String(localized: "This speaker is no longer in the transcript.")
        case SpeakerSaveError.notLabelable: failure(.notLabelable)
        default: HistoryText.message(for: error)
        }
    }
}
