import AVCore
import Foundation

public enum AudioSourceError: Error, Hashable, Sendable {
    case permissionDenied
    case unavailable(String)
}

public enum AudioSourceEvent: Sendable {
    /// Samples in `PCMFormat.capture`: 48 kHz, mono, 16 bit.
    case audio([Int16])
    /// The system took the audio away. Nothing arrives until `open` is called again.
    case interruptionBegan
    /// The interruption is over. `shouldResume` is the system's advice.
    case interruptionEnded(shouldResume: Bool)
    /// Another microphone is in use. With `needsReopen` the source has stopped
    /// delivering and must be opened again.
    case inputChanged(AudioInputDescriptor?, needsReopen: Bool)
    /// The system's audio service restarted; every audio object is dead. The
    /// source must be opened again.
    case mediaServicesReset
    /// The source stopped and does not know why.
    case failed(String)
}

/// Where a capture's audio comes from. One source serves one capture.
///
/// - `open` and `close` may be called many times, one call at a time.
/// - `open` on an open source rebuilds it and holds on to the system's audio
///   session. In the background a session that was given up may not come back, so a
///   route change must not go through `close`.
/// - After a failed `open` nothing is delivered until the next successful one.
/// - `close` gives the microphone back to the system. After `close` has returned no more audio is delivered, but the end of an
///   interruption still is.
/// - After `shutDown` nothing is delivered at all.
/// - `deliver` may be called on any thread and never blocks.
public protocol AudioSource: Sendable {
    func open(deliver: @escaping @Sendable (AudioSourceEvent) -> Void) async throws(AudioSourceError) -> AudioInputDescriptor?
    func close() async
    func shutDown() async
}
