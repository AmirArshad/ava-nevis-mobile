import AVCore
import Foundation

/// What can be done to the one recorder from outside the Record screen.
///
/// The app implements this once and registers it at launch; the intents (Siri,
/// Shortcuts, Action Button, Control Center, Live Activity) know nothing else.
///
/// There is no discard here on purpose. Discarding destroys audio, so it stays in
/// the app behind a confirmation.
public protocol RecordingActions: Sendable {
    func status() async -> RecorderStatus

    /// Hands a start to the Record screen, which goes through its normal flow: the
    /// one-time reminder, the microphone permission, then the recorder. Call it only
    /// when the app is in the foreground. It never starts the recorder itself.
    ///
    /// - Parameter audioOnly: `nil` means the user's own setting.
    func requestStart(audioOnly: Bool?) async -> RecordingStartOutcome

    /// Stops and saves with `Recorder.stop()`, then hands the recording to the
    /// transcription queue the same way the Record screen does.
    func stop() async throws(RecorderError) -> StoppedRecording

    func pause() async throws(RecorderError)
    func resume() async throws(RecorderError)

    /// Marks the current position and returns it, or `nil` when nothing was marked.
    func mark() async -> TimeInterval?
}

/// What became of a start that was handed to the Record screen.
public enum RecordingStartOutcome: Hashable, Sendable {
    /// Audio is arriving.
    case recording
    /// The microphone is open, but no audio has arrived yet.
    case openWithoutAudio
    /// The Record screen has the request and is not recording (yet): it shows the
    /// reminder, asks for the microphone or explains a problem.
    case waitingInApp
    /// A session was open already. Nothing was changed.
    case alreadyOpen(RecorderPhase)
    /// The Record screen did not come up. The request is withdrawn, so that it
    /// cannot start a recording later, when nobody expects one.
    case notShown
    /// The app is locked. The Record screen gets the request when the user unlocks
    /// soon; otherwise it is dropped.
    case waitsForUnlock
    /// An earlier start is still on its way. This one was not carried out.
    case alreadyStarting
    /// First launch is not finished. Nothing starts, now or later.
    case needsSetup
}
