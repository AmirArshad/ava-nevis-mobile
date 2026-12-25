/// What may happen to a recording from outside the app (Siri, Shortcuts, the Action
/// Button, Control Center, the Live Activity) and from the lock cover.
///
/// The policy, in one place:
/// - The lock never stops, pauses or changes a recording.
/// - Stop, Pause, Resume and Mark are always allowed. They reveal nothing, and the
///   owner must never be cut off from ending a recording. Their answers never name
///   the recording.
/// - A start never opens the microphone behind a cover. While the app is locked the
///   request waits for the unlock, for a short time only: see `RecordingStartRequests`.
/// - During first launch a start is refused. It must not come as a surprise when the
///   setup is finished.
/// - History and transcripts need authentication: see `AppLockController`.
enum RecordingStartAccess: Equatable {
    case open
    /// The app is still starting. The request waits like one whose screen is not up yet.
    case loading
    case locked
    case needsSetup

    static func current(isLoaded: Bool, firstLaunchDone: Bool, isLocked: Bool) -> RecordingStartAccess {
        if !firstLaunchDone { return .needsSetup }
        if isLocked { return .locked }
        return isLoaded ? .open : .loading
    }
}
