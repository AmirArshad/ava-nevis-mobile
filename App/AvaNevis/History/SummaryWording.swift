import AVCore
import Foundation

/// The words around a summary. None of them come from the summary itself.
@MainActor
enum SummaryWording {
    static var disclaimer: String { String(localized: "Disclaimer: Details may be wrong. Check the recording.") }

    static func madeOn(_ summary: RecordingSummary, thisModel: String) -> String {
        guard let device = summary.device else { return String(localized: "Made on your computer") }
        if device.model == thisModel { return String(localized: "Made on this \(HistoryText.device)") }
        return String(localized: "Made on another \(device.name)")
    }

    static func section(_ key: String) -> String {
        switch key {
        case SummarySection.keyPoints: return String(localized: "Key points")
        case SummarySection.outcomes: return String(localized: "Outcomes and takeaways")
        case SummarySection.nextSteps: return String(localized: "Next steps")
        case SummarySection.openQuestions: return String(localized: "Open questions")
        case "key_qa": return String(localized: "Key questions and answers")
        default:
            // The desktop has more, and can have new ones.
            let words = key.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }

    static func language(_ code: String) -> String {
        code.isEmpty ? String(localized: "this language") : Locale.current.localizedString(forIdentifier: code) ?? code
    }

    static func unavailable(_ availability: SummaryAvailability) -> String? { unavailable(availability, writer: .apple) }
    static func failure(_ failure: SummaryFailure) -> String { Self.failure(failure, writer: .apple) }

    /// Why no summary can be made. `nil` when one can.
    /// - Parameter writer: who was asked.
    static func unavailable(_ availability: SummaryAvailability, writer: SummaryWriter) -> String? {
        let name = SummaryModels.name(writer)
        return switch availability {
        case .ready: nil
        case .deviceNotEligible: String(localized: "This \(HistoryText.device) can’t run Apple Intelligence.")
        case .turnedOff: String(localized: "Turn on Apple Intelligence in Settings to make a summary.")
        case .notReady: String(localized: "Apple Intelligence is still getting ready. Try again later.")
        case .needsSetup: String(localized: "\(name) isn’t set up.")
        case .tooLittleMemory: String(localized: "This \(HistoryText.device) doesn’t have enough memory for \(name).")
        case .unsupportedLanguage(let code): String(localized: "\(name) can’t summarise \(language(code)) on this \(HistoryText.device).")
        case .tooLittleSpeech: String(localized: "There isn’t enough speech to summarise.")
        }
    }

    static func failure(_ failure: SummaryFailure, writer: SummaryWriter) -> String {
        let name = SummaryModels.name(writer)
        return switch failure {
        case .unavailable(let availability): unavailable(availability, writer: writer) ?? String(localized: "Try again.")
        case .refused: String(localized: "\(name) declined to summarise this recording.")
        case .busy: String(localized: "\(name) is busy. Try again later.")
        case .transcriptChanged: String(localized: "The transcript changed while the summary was being made.")
        case .unusable: String(localized: "\(name) didn’t return a usable summary.")
        case .notLoaded: String(localized: "\(name) couldn’t be loaded. Close other apps and try again.")
        case .storage(let reason): reason
        }
    }

    static func waiting(_ reason: SummaryWaitReason) -> String {
        switch reason {
        case .deviceBusy: String(localized: "Waiting for other work on this \(HistoryText.device)")
        case .recording: String(localized: "Waiting for the recording to finish")
        case .appNotActive: String(localized: "Summary paused")
        case .deviceTooHot: String(localized: "Waiting for this \(HistoryText.device) to cool down")
        }
    }

    static func ranges(_ ranges: [SummaryRange]) -> String {
        ranges.map { "\u{2066}\(formatTranscriptTimestamp($0.start))–\(formatTranscriptTimestamp($0.end))\u{2069}" }.formatted(.list(type: .and))
    }

    static func spokenRanges(_ ranges: [SummaryRange]) -> String {
        ranges.map { String(localized: "\(DurationText.spoken($0.start)) to \(DurationText.spoken($0.end))") }.formatted(.list(type: .and))
    }
}
