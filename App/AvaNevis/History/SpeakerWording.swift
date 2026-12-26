import AVCore
import Foundation

/// The words around speakers.
@MainActor
enum SpeakerWording {
    /// Which engine found them, and that it can be wrong.
    static func source(_ result: RecordingSpeakers.Result?) -> String {
        let caution = String(localized: "Speakers can be mixed up.")
        guard let result else { return caution }
        guard let engine = SpeakerEngineName.label(result.model) else { return String(localized: "Speakers found on your computer.") + " " + caution }
        return String(localized: "Speakers found by \(engine).") + " " + caution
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
        case .needsSetup: String(localized: "The speaker models are not installed.")
        case .transcriptChanged: String(localized: "The transcript or its names changed while speakers were being found.")
        case .notLabelable: String(localized: "Speakers can’t be added to this transcript. It has no times or was written differently.")
        case .engine(let reason), .storage(let reason): reason
        }
    }

    static func waiting(_ reason: SpeakerWaitReason) -> String {
        switch reason {
        case .transcription: String(localized: "Waiting for another transcription")
        case .summary: String(localized: "Waiting for a summary")
        case .speakers: String(localized: "Waiting for another recording’s speakers")
        case .recording: String(localized: "Waiting for the recording to finish")
        case .appNotActive: String(localized: "Finding speakers paused")
        }
    }

    /// What becomes of names when speakers are looked for again.
    static func namesMessage(_ handwork: TranscriptHandwork) -> String {
        String(localized: "Your names won’t be carried over: \(HistoryText.list(handwork.speakerNames)).") + "\n\n"
            + String(localized: "You can keep the old transcript as an older version. Replacing deletes it and its names permanently.")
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
