import AVCore
import Foundation

/// The words around a summary. None of them come from the summary itself.
@MainActor
enum SummaryWording {
    /// Stands under every summary and before one is made. A summary of an appointment can be
    /// about health: Apple asks apps to send people to their doctor there.
    static func caution(_ writer: SummaryWriter?, _ format: SummaryFormat?) -> String {
        let caution = oftenWrong(writer, format) ?? String(localized: "Disclaimer: Made by AI. Details may be wrong. Check the recording.")
        guard format == .appointment else { return caution }
        return caution + " " + String(localized: "For health questions, ask your doctor.")
    }

    /// Where a writer often gets details wrong: Apple's model in four formats. The warning for it, else `nil`.
    static func oftenWrong(_ writer: SummaryWriter?, _ format: SummaryFormat?) -> String? {
        guard writer == .apple else { return nil }
        return switch format {
        case .appointment: String(localized: "Apple Intelligence often gets details wrong in appointment summaries. Check the recording.")
        case .lecture: String(localized: "Apple Intelligence often gets details wrong in lecture summaries. Check the recording.")
        case .podcast: String(localized: "Apple Intelligence often gets details wrong in podcast summaries. Check the recording.")
        case .music: String(localized: "Apple Intelligence often gets details wrong in music summaries. Check the recording.")
        default: nil
        }
    }

    /// Who would write it, before there is one. A downloaded model is not named there.
    static func uses(_ writer: SummaryWriter) -> String {
        writer == .apple
            ? String(localized: "Uses \(SummaryModels.name(writer)) on this \(HistoryText.device).")
            : String(localized: "Uses the downloaded model on this \(HistoryText.device).")
    }

    static func madeOn(_ summary: RecordingSummary, thisModel: String) -> String {
        guard let device = summary.device else { return String(localized: "Made on your computer") }
        if device.model == thisModel { return String(localized: "Made on this \(HistoryText.device)") }
        return String(localized: "Made on another \(device.name)")
    }

    /// The tag's label, the desktop's. What goes with "Other" is "General".
    static func formatName(_ format: SummaryFormat) -> String {
        format == .other ? String(localized: "General") : TagWording.label(format.rawValue) ?? format.rawValue
    }

    static func formatLine(_ format: SummaryFormat) -> String { String(localized: "\(formatName(format)) format") }

    /// What sets one choice apart: the format a plain tap makes.
    static func formatMark(_ format: SummaryFormat, tag: String?) -> String? {
        guard format == SummaryFormat(tag: tag) else { return nil }
        return TagWording.label(tag) == nil ? String(localized: "Default") : String(localized: "Recording tag")
    }

    static func spokenChoice(_ format: SummaryFormat, tag: String?) -> String {
        let name = formatName(format)
        guard format == SummaryFormat(tag: tag) else { return name }
        return TagWording.label(tag) == nil ? String(localized: "\(name), default") : String(localized: "\(name), recording tag")
    }

    /// The desktop's words for every part of its formats, in sentence case.
    static func section(_ key: String) -> String {
        switch key {
        case SummarySection.keyPoints: return String(localized: "Key points")
        case SummarySection.outcomes: return String(localized: "Outcomes and takeaways")
        case SummarySection.nextSteps: return String(localized: "Next steps")
        case SummarySection.openQuestions: return String(localized: "Open questions")
        case "topics": return String(localized: "Topics")
        case "decisions": return String(localized: "Decisions")
        case "action_items": return String(localized: "Action items")
        case "risks": return String(localized: "Risks")
        case "key_findings": return String(localized: "Key findings")
        case "advice_and_guidance": return String(localized: "Advice and guidance")
        case "instructions_or_prep": return String(localized: "Prep and instructions")
        case "questions_to_follow_up": return String(localized: "Questions to follow up")
        case "call_details": return String(localized: "Call details")
        case "outcomes_and_commitments": return String(localized: "Outcomes and commitments")
        case "unresolved_issues": return String(localized: "Unresolved issues")
        case "background_and_themes": return String(localized: "Background and themes")
        case "key_qa": return String(localized: "Key questions and answers")
        case "notable_quotes": return String(localized: "Notable quotes")
        case "signals_and_highlights": return String(localized: "Signals and highlights")
        case "follow_up_questions": return String(localized: "Follow-up questions")
        case "core_concepts": return String(localized: "Core concepts")
        case "examples_and_cases": return String(localized: "Examples and cases")
        case "key_takeaways": return String(localized: "Key takeaways")
        case "study_questions": return String(localized: "Study questions")
        case "chapters_and_segments": return String(localized: "Chapters and segments")
        case "key_insights": return String(localized: "Key insights")
        case "references_mentioned": return String(localized: "References mentioned")
        case "sections": return String(localized: "Sections")
        case "demos_or_steps": return String(localized: "Demos and steps")
        case "key_thoughts": return String(localized: "Key thoughts")
        case "ideas": return String(localized: "Ideas")
        case "reminders_and_todos": return String(localized: "Reminders and to-dos")
        case "problem_or_goal": return String(localized: "Problem or goal")
        case "ideas_explored": return String(localized: "Ideas explored")
        case "standout_concepts": return String(localized: "Standout concepts")
        case "tradeoffs_and_concerns": return String(localized: "Trade-offs and concerns")
        case "next_experiments": return String(localized: "Next experiments")
        case "musical_ideas": return String(localized: "Musical ideas")
        case "lyrics_and_themes": return String(localized: "Lyrics and themes")
        case "mix_and_arrangement": return String(localized: "Mix and arrangement")
        case "next_takes": return String(localized: "Next takes")
        default:
            // The desktop can have new ones.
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
        case .turnedOff: String(localized: "Apple Intelligence is off. In the Settings app, open Apple Intelligence & Siri and turn on Apple Intelligence.")
        case .notReady: String(localized: "Apple Intelligence is getting ready. Try again later.")
        case .needsSetup: String(localized: "\(name) isn’t set up.")
        case .tooLittleMemory: String(localized: "This \(HistoryText.device) doesn’t have enough memory for \(name).")
        case .unsupportedLanguage(let code): String(localized: "\(name) can’t summarise \(language(code)) on this \(HistoryText.device).")
        case .tooLittleSpeech: String(localized: "There isn’t enough speech to summarise.")
        }
    }

    static func failure(_ failure: SummaryFailure, writer: SummaryWriter) -> String {
        let name = SummaryModels.name(writer)
        return switch failure {
        case .noTranscript: String(localized: "This recording has no transcript.")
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
        case .deviceBusy: String(localized: "Waiting for other work")
        case .recording: String(localized: "Waiting for the recording to finish")
        case .appNotActive: String(localized: "Summary paused")
        // As on the page of all tasks.
        case .transcript: QueueWording.waiting(.needs(.transcription), isNext: false, device: HistoryText.device)
        case .speakers: QueueWording.waiting(.needs(.speakers), isNext: false, device: HistoryText.device)
        case .needsSetup: QueueWording.waiting(.needsModel(nil), isNext: false, device: HistoryText.device)
        case .deviceTooHot: QueueWording.waiting(.tooHot, isNext: false, device: HistoryText.device)
        case .lowMemory: QueueWording.waiting(.lowMemory, isNext: false, device: HistoryText.device)
        case .paused: QueueWording.waiting(.paused, isNext: false, device: HistoryText.device)
        }
    }

    static func ranges(_ ranges: [SummaryRange]) -> String {
        ranges.map { "\u{2066}\(formatTranscriptTimestamp($0.start))–\(formatTranscriptTimestamp($0.end))\u{2069}" }.formatted(.list(type: .and))
    }

    static func spokenRanges(_ ranges: [SummaryRange]) -> String {
        ranges.map { String(localized: "\(DurationText.spoken($0.start)) to \(DurationText.spoken($0.end))") }.formatted(.list(type: .and))
    }
}
