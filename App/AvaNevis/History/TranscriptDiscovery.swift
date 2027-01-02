import AVCore
import Foundation

/// Pure eligibility helpers for gentle contextual discovery inside Library transcripts.
/// These never restrict manual speaker finding or manual use of the Summary tab.
enum TranscriptDiscovery {
    /// Matches `SummaryTuning.leastSpeech` in `AVSummaries`.
    static let minimumSpeechCharacters = 80

    /// Returns `true` when `segments` contain at least 80 letters or digits in `segment.text`.
    /// Counts all scripts equally (including Persian and Arabic) and ignores whitespace,
    /// punctuation, timestamps, and speaker names.
    static func hasEnoughSpeech(_ segments: [TranscriptSegment]) -> Bool {
        var count = 0
        for segment in segments {
            for character in segment.text where character.isLetter || character.isNumber {
                count += 1
                if count >= minimumSpeechCharacters { return true }
            }
        }
        return false
    }
}

/// What is still to download before speakers can be found, as the discovery card says it.
struct SpeakerDownload: Equatable {
    enum Size: Equatable {
        case noDownloadNeeded
        case bytes(Int64)
        case unavailable
    }

    let id: ModelID
    let size: Size

    var text: String {
        switch size {
        case .noDownloadNeeded: String(localized: "No download needed")
        case .bytes(let count): String(localized: "One-time download · \(ModelSetupPresentation.bytes(count))")
        case .unavailable: String(localized: "Size unavailable")
        }
    }
}

/// Pure eligibility rule for showing the Speakers discovery card above a transcript.
enum SpeakerDiscovery {
    static func shouldShowOffer(
        phase: RecordingDetailModel.Phase,
        transcriptProblem: String?,
        recordingTranscription: TranscriptionStatus?,
        canFindSpeakers: Bool,
        isNew: Bool,
        segments: [TranscriptSegment],
        availability: SpeakerAvailability?,
        isWorking: Bool,
        hasFailure: Bool,
        hasOutcome: Bool,
        hasActiveSpeakerDownload: Bool,
        offerDismissed: Bool
    ) -> Bool {
        guard phase == .ready,
              transcriptProblem == nil,
              recordingTranscription == .completed,
              canFindSpeakers,
              isNew,
              availability == .needsSetup,
              !isWorking,
              !hasFailure,
              !hasOutcome,
              !hasActiveSpeakerDownload,
              !offerDismissed else { return false }
        return TranscriptDiscovery.hasEnoughSpeech(segments)
    }
}

/// Pure eligibility rule for showing the Summaries discovery row after a transcript.
enum SummaryDiscovery: Equatable {
    case ready
    case setup

    var title: String {
        switch self {
        case .ready: String(localized: "Summarise this recording")
        case .setup: String(localized: "Set up summaries")
        }
    }

    @MainActor
    var line: String {
        switch self {
        case .ready: String(localized: "Make a summary on this \(HistoryText.device).")
        case .setup: String(localized: "Summarise recordings on this \(HistoryText.device).")
        }
    }

    static func offer(
        phase: RecordingDetailModel.Phase,
        transcriptProblem: String?,
        transcription: TranscriptionStatus?,
        segments: [TranscriptSegment],
        availability: SummaryAvailability?,
        writer: SummaryWriter,
        fit: SummaryModelFit,
        wayOn: SummaryWayOn?,
        hasLoadedSummaries: Bool,
        hasSummaries: Bool,
        summaryProblem: String?,
        isWorking: Bool,
        hasFailure: Bool,
        offerDismissed: Bool
    ) -> SummaryDiscovery? {
        guard phase == .ready,
              transcriptProblem == nil,
              transcription == .completed,
              let availability,
              hasLoadedSummaries,
              !hasSummaries,
              summaryProblem == nil,
              !isWorking,
              !hasFailure,
              !offerDismissed,
              TranscriptDiscovery.hasEnoughSpeech(segments) else { return nil }
        return switch availability {
        case .ready: .ready
        case .needsSetup: (writer == .apple || fit == .fits) ? .setup : nil
        case .turnedOff: .setup
        case .unsupportedLanguage, .deviceNotEligible, .tooLittleMemory, .notReady:
            wayOn?.model != nil ? .setup : nil
        case .tooLittleSpeech: nil
        }
    }
}
