import AVCore
import Foundation

/// What an intent answers. Every sentence Siri says or Shortcuts shows is here.
public enum RecordingReply: Hashable, Sendable {
    case started
    case startedWithoutAudio
    case startWaitsInApp
    case startNotShown
    case startWaitsForUnlock
    case startNeedsSetup
    case alreadyOpen(RecorderPhase)
    case saved(TimeInterval)
    case savedEndedEarly(TimeInterval)
    case nothingToSave
    case nothingRecording
    case paused
    case alreadyPaused
    case resumed
    case marked(TimeInterval)
    case notMarkedWhile(RecorderPhase)
    /// Audio could not be written, and none had been.
    case endedUnsaved
    /// Nothing was changed because the recorder is between two states.
    case busy(RecorderPhase)

    /// Length of the recording that was saved.
    public var savedDuration: TimeInterval? {
        switch self {
        case .saved(let duration), .savedEndedEarly(let duration): duration
        default: nil
        }
    }

    public var text: LocalizedStringResource {
        switch self {
        case .started: "Recording."
        case .startedWithoutAudio: "The microphone is open, but no audio is arriving yet. Check AvaNevis."
        case .startWaitsInApp: "Not recording yet. Continue in AvaNevis."
        case .startNotShown: "Not recording. Open AvaNevis and start there."
        case .startWaitsForUnlock: "Unlock AvaNevis to start recording."
        case .startNeedsSetup: "Not recording. Finish setting up AvaNevis first."
        case .alreadyOpen(.paused): "A recording is already open and paused. Nothing was changed."
        case .alreadyOpen(.interrupted): "A recording is already open and interrupted. Nothing was changed."
        case .alreadyOpen(.recording): "AvaNevis is already recording. Nothing was changed."
        case .alreadyOpen(let phase), .busy(let phase): Self.busyText(phase)
        case .saved(let duration): "Recording saved, \(Self.spoken(duration))."
        case .savedEndedEarly(let duration): "The recording ended early and was saved, \(Self.spoken(duration))."
        case .nothingToSave: "No audio had arrived, so there was nothing to save."
        case .nothingRecording: "AvaNevis is not recording."
        case .paused: "Recording paused."
        case .alreadyPaused: "The recording is already paused."
        case .resumed: "Recording again."
        case .marked(let position): "Moment marked at \(Self.spoken(position))."
        case .notMarkedWhile(.paused): "Not marked. The recording is paused."
        case .notMarkedWhile: "Not marked. The recording is interrupted."
        case .endedUnsaved: "Not marked. Audio could not be written, so the recording ended and nothing was saved."
        }
    }

    private static func busyText(_ phase: RecorderPhase) -> LocalizedStringResource {
        switch phase {
        case .starting: "The recording is just starting. Nothing was changed."
        case .stopping: "The recording is being saved."
        case .cancelling: "The recording is being discarded in AvaNevis."
        default: "AvaNevis is busy. Nothing was changed."
        }
    }

    static func spoken(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds.isFinite ? seconds.rounded(.down) : 0))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}

/// A command that was tried and failed. Siri and Shortcuts show these sentences only
/// because of the protocol; any other error would read "something went wrong".
public enum RecordingIntentError: Error, Hashable, Sendable, CustomLocalizedStringResourceConvertible {
    case notSaved
    case notStopped
    case notPaused
    case notResumed
    case microphoneOff

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notSaved: "The recording could not be saved. Its audio is kept. Open AvaNevis to recover it."
        case .notStopped: "The recording could not be stopped. Open AvaNevis."
        case .notPaused: "The recording could not be paused. Open AvaNevis."
        case .notResumed: "The recording could not continue. The audio so far is kept. Open AvaNevis."
        case .microphoneOff: "Microphone access is off, so the recording cannot continue. The audio so far is kept."
        }
    }
}
