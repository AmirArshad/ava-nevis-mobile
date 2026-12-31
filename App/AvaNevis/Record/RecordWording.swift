import AVCore
import UIKit

/// Every sentence on the Record screen, the recovery sheet and in the
/// notifications that is not a plain label. Kept together for the copy pass.
///
/// The rule behind them: never soften a state in which audio is not recorded or
/// not saved, and never claim more than the recorder has reported.
enum RecordWording {
    /// A recording was not saved, and what is left of it cannot be looked at now. Never "no audio".
    static var audioNotChecked: String {
        String(localized: "Its audio can’t be checked right now. Look under Needs attention in Library.")
    }

    @MainActor static var device: String { SettingsDependencies.deviceName }

    // MARK: Time

    /// Rounded down, so it never promises more than there is.
    static func timeLeft(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 60 else { return String(localized: "Less than a minute left") }
        let minutes = Int(seconds / 60)
        let rounded = minutes >= 60 ? Duration.seconds(minutes / 60 * 3600) : .seconds(minutes * 60)
        let text = rounded.formatted(.units(allowed: [.hours, .minutes], width: .wide))
        return String(localized: "About \(text) left")
    }

    static func length(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds.isFinite ? seconds.rounded(.down) : 0))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    // MARK: Ends

    /// Why a recording ended without the user. `nil` for an ordinary Stop.
    static func endedEarly(_ reason: CaptureEndReason, device: String) -> String? {
        switch reason {
        case .stopped:
            nil
        case .interruptionNotResumed:
            String(localized: "Interrupted and could not continue.")
        case .inputLost:
            String(localized: "The microphone was lost and could not be reopened.")
        case .storageFull:
            // The recorder uses this reason for a full and for a defective storage.
            String(localized: "Could not write more audio to this \(device)’s storage.")
        case .recoveredAfterInterruption:
            String(localized: "Cut off before you stopped it.")
        }
    }

    // MARK: Errors

    enum Action { case start, pause, resume, stop, discard, recover, discardRecovered }

    struct Message: Equatable, Sendable {
        var title: String
        var detail: String
    }

    /// `nil` when there is nothing to tell: another request of the user won.
    static func message(for error: RecorderError, during action: Action, device: String) -> Message? {
        switch error {
        case .superseded:
            return nil
        case .microphoneDenied:
            return Message(
                title: String(localized: "Microphone access is off"),
                detail: action == .resume
                    ? String(localized: "Audio so far is on this \(device). Allow the microphone in Settings, or stop to save.")
                    : String(localized: "Nothing was recorded. Allow the microphone in Settings.")
            )
        case .storageFull:
            return Message(
                title: String(localized: "Not enough storage to record"),
                detail: String(localized: "Nothing was recorded. Free some space on this \(device), then try again.")
            )
        case .startFailed(let reason):
            return action == .resume
                ? Message(
                    title: String(localized: "Recording did not continue"),
                    detail: String(localized: "\(reason) Audio so far is on this \(device).")
                )
                : Message(
                    title: String(localized: "Recording did not start"),
                    detail: String(localized: "Nothing was recorded. \(reason)")
                )
        case .invalidState(let phase):
            if action == .start {
                return Message(
                    title: String(localized: "Recording did not start"),
                    detail: String(localized: "Another recording is still open. Stop it first.")
                )
            }
            return Message(
                title: String(localized: "That was not possible"),
                detail: phase == .idle
                    ? String(localized: "No recording is open.")
                    : String(localized: "The recording is busy. Try again in a moment.")
            )
        case .saveFailed(let why):
            let reason = why.text
            switch action {
            case .discardRecovered:
                return Message(
                    title: String(localized: "Nothing was deleted"),
                    detail: String(localized: "The recording is still on this \(device). \(reason)")
                )
            case .discard:
                return Message(
                    title: String(localized: "Recording not discarded"),
                    detail: String(localized: "The audio is still on this \(device) and may be offered for recovery. \(reason)")
                )
            case .recover:
                return Message(
                    title: String(localized: "Recording not saved"),
                    detail: String(localized: "Audio is still on this \(device). Try again. \(reason)")
                )
            default:
                return Message(
                    title: String(localized: "Recording not saved"),
                    detail: String(localized: "Audio is kept on this \(device) for recovery. \(reason)")
                )
            }
        case .noAudio:
            return action == .recover
                ? Message(
                    title: String(localized: "Nothing to save"),
                    detail: String(localized: "No audio found to save.")
                )
                : Message(
                    title: String(localized: "No recording saved"),
                    detail: String(localized: "No audio arrived.")
                )
        }
    }
}

/// What happens to the audio after Stop. Shown before the recording starts.
enum AfterStopPlan: Equatable, Sendable {
    case audioOnly
    case noLanguage
    case transcribe
    case needsDownload
    /// The system has not said yet whether it takes the language.
    case checkingLanguage
    /// Nobody here takes the language, or the engine kept for it does not.
    case unsupportedLanguage(String)
    case unsupportedDevice(reason: String)

    /// The offer above it, or nothing being missing, says as much. Then the line makes room for
    /// one that is there only before the first recording.
    var canMakeRoom: Bool {
        switch self {
        case .transcribe, .needsDownload, .noLanguage, .checkingLanguage: true
        case .audioOnly, .unsupportedLanguage, .unsupportedDevice: false
        }
    }

    func text(device: String) -> String {
        switch self {
        case .audioOnly:
            String(localized: "Saves audio on this \(device), without transcribing.")
        case .noLanguage:
            String(localized: "Saves on this \(device). Choose a language to transcribe.")
        case .transcribe:
            String(localized: "Transcribes on this \(device).")
        case .needsDownload:
            String(localized: "Saves now. Text needs a download.")
        case .checkingLanguage:
            String(localized: "Saves now. Checking your language.")
        case .unsupportedLanguage(let language):
            String(localized: "Saves now. \(LanguageNames.waits(language, device: device))")
        case .unsupportedDevice(let reason):
            String(localized: "Saves without transcribing. \(reason)")
        }
    }
}

/// What became of the transcription of a saved recording.
enum TranscriptionOutcome: Equatable, Sendable {
    case audioOnly
    case noEngine
    case queued(engine: String, state: TranscriptionJobState)
    case notQueued(String)
    /// The job completed, and its transcript has no words.
    case noSpeech

    func text(device: String) -> String {
        switch self {
        case .audioOnly:
            String(localized: "Audio only, not transcribed.")
        case .noEngine:
            String(localized: "Not transcribed yet.")
        case .notQueued(let reason):
            String(localized: "Not transcribed. \(reason)")
        case .noSpeech:
            String(localized: "No speech found.")
        case .queued(let engine, let state):
            switch state {
            case .waiting(.needsModelSetup):
                String(localized: "Waiting for a download.")
            case .waiting(.appNotActive):
                String(localized: "Transcription paused. Continues while AvaNevis is open.")
            case .waiting:
                String(localized: "Waiting to transcribe on this \(device) with \(engine).")
            case .preparing, .running:
                String(localized: "Transcribing on this \(device) with \(engine).")
            case .completed:
                String(localized: "Transcribed on this \(device) with \(engine).")
            case .failed(_, let message):
                if let message, !message.isEmpty {
                    String(localized: "Transcription failed. \(message)")
                } else {
                    String(localized: "Transcription failed.")
                }
            }
        }
    }
}
