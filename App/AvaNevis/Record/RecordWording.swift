import AVCore
import UIKit

/// Every sentence on the Record screen, the recovery sheet and in the
/// notifications that is not a plain label. Kept together for the copy pass.
///
/// The rule behind them: never soften a state in which audio is not recorded or
/// not saved, and never claim more than the recorder has reported.
enum RecordWording {
    @MainActor static var device: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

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
            String(localized: "The recording was interrupted and could not continue, so it ended early.")
        case .inputLost:
            String(localized: "The microphone was lost and could not be opened again, so the recording ended early.")
        case .storageFull:
            // The recorder uses this reason for a full and for a defective storage.
            String(localized: "No more audio could be written to this \(device)’s storage, so the recording ended early.")
        case .recoveredAfterInterruption:
            String(localized: "The recording was cut off before you stopped it, so it ended early.")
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
                    ? String(localized: "Recording cannot continue. The audio so far is on this \(device). Allow the microphone for AvaNevis in Settings, or stop to save it.")
                    : String(localized: "Nothing was recorded. Allow the microphone for AvaNevis in Settings.")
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
                    detail: String(localized: "The microphone could not be opened: \(reason) The audio so far is on this \(device).")
                )
                : Message(
                    title: String(localized: "Recording did not start"),
                    detail: String(localized: "Nothing was recorded. The microphone could not be opened: \(reason)")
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
        case .saveFailed(let reason):
            switch action {
            case .discardRecovered:
                return Message(
                    title: String(localized: "Nothing was deleted"),
                    detail: String(localized: "The capture is still on this \(device). \(reason)")
                )
            case .discard:
                return Message(
                    title: String(localized: "Recording not discarded"),
                    detail: String(localized: "The audio is still on this \(device) and may be offered for recovery. \(reason)")
                )
            case .recover:
                return Message(
                    title: String(localized: "Recording not saved"),
                    detail: String(localized: "The audio is still on this \(device), and you can try again. \(reason)")
                )
            default:
                return Message(
                    title: String(localized: "Recording not saved"),
                    detail: String(localized: "The audio is safe on this \(device) and will be offered for recovery. \(reason)")
                )
            }
        case .noAudio:
            return action == .recover
                ? Message(
                    title: String(localized: "Nothing to save"),
                    detail: String(localized: "No audio that can be saved was found.")
                )
                : Message(
                    title: String(localized: "No recording saved"),
                    detail: String(localized: "No audio arrived, so there was nothing to save.")
                )
        }
    }
}

/// What happens to the audio after Stop. Shown before the recording starts.
enum AfterStopPlan: Equatable, Sendable {
    case audioOnly
    case noEngine
    case transcribe(engine: String)
    case needsSetup(engine: String)
    case unsupportedLanguage(engine: String)
    case unsupportedDevice(engine: String, reason: String)

    func text(device: String) -> String {
        switch self {
        case .audioOnly:
            String(localized: "After you stop, the audio is saved on this \(device). It is not transcribed.")
        case .noEngine:
            String(localized: "After you stop, the recording is saved on this \(device). Choose a transcription engine in Settings to transcribe it.")
        case .transcribe(let engine):
            String(localized: "After you stop, the recording is saved, then transcribed on this \(device) with \(engine).")
        case .needsSetup(let engine):
            String(localized: "After you stop, the recording is saved and waits. Set up \(engine) in Settings to transcribe it on this \(device).")
        case .unsupportedLanguage(let engine):
            String(localized: "After you stop, the recording is saved but not transcribed. \(engine) does not support the chosen language.")
        case .unsupportedDevice(let engine, let reason):
            String(localized: "After you stop, the recording is saved but not transcribed. \(engine) cannot run on this \(device): \(reason)")
        }
    }
}

/// What became of the transcription of a saved recording.
enum TranscriptionOutcome: Equatable, Sendable {
    case audioOnly
    case noEngine
    case queued(engine: String, state: TranscriptionJobState)
    case notQueued(String)

    func text(device: String) -> String {
        switch self {
        case .audioOnly:
            String(localized: "Audio only. It is not transcribed.")
        case .noEngine:
            String(localized: "Not transcribed yet. Choose a transcription engine in Settings.")
        case .notQueued(let reason):
            String(localized: "Not transcribed. \(reason)")
        case .queued(let engine, let state):
            switch state {
            case .waiting(.needsModelSetup):
                String(localized: "Waiting to be transcribed. Set up \(engine) in Settings first.")
            case .waiting(.appNotActive):
                String(localized: "Transcription is paused. It continues while AvaNevis is open.")
            case .waiting:
                String(localized: "Waiting to be transcribed on this \(device) with \(engine).")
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
