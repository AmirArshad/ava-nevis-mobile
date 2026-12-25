import Foundation

/// Decides who may change the app's audio session. An app has one, and the last
/// change to it wins, so playback that starts at the wrong moment would take the
/// microphone away from a recording.
///
/// A recording wins: it never asks, it only says when it begins and ends. Its
/// first open can still wait for a change by playback that is under way, so a
/// system call that hangs there delays that start until the start's own limit.
/// Playback makes each change through `ifNotRecording`, which checks and changes in
/// one step. Asking the recorder for its status first is not enough, because a
/// recording can begin between the answer and the change.
public final class AudioSessionGate: @unchecked Sendable {
    /// The one for the app's real audio session.
    public static let shared = AudioSessionGate()

    private let lock = NSLock()
    /// The microphone of an ended recording can still be closing when the next opens.
    private var recordings = 0

    public init() {}

    /// Call before a recording first touches the session. When it returns, no change
    /// by playback is under way and none can begin.
    public func recordingBegins() { lock.withLock { recordings += 1 } }

    /// Call once for each `recordingBegins`, after the last change to the session.
    public func recordingEnded() { lock.withLock { recordings -= 1 } }

    /// Makes the change unless a recording has the session. Returns whether it did.
    public func ifNotRecording(_ change: () throws -> Void) rethrows -> Bool {
        try lock.withLock {
            guard recordings == 0 else { return false }
            try change()
            return true
        }
    }
}
