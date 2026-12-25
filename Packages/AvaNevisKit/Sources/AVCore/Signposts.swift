import os

/// Intervals for Instruments, to measure the app on a device.
///
/// A signpost costs next to nothing while no tool records it, and nothing at all
/// where no code reaches it. Nothing here leaves the device: the system keeps
/// signposts for a tool on a connected Mac and for nothing else.
///
/// The names are fixed, so that measurements can be compared across versions:
/// `launch.firstFrame`, `capture.commit`, `capture.writePiece`,
/// `capture.writeManifest`, `capture.opusAppend`, `capture.stopSave`,
/// `transcription.window`, `library.list`, `library.loadTranscript`,
/// `library.searchColdBuild`, `library.searchQuery`.
public enum Signposts {
    public static let signposter = OSSignposter(subsystem: "AvaNevis", category: .pointsOfInterest)

    /// Measures `work` as one interval.
    @inlinable
    public static func interval<T, E: Error>(_ name: StaticString, _ work: () throws(E) -> T) throws(E) -> T {
        let state = signposter.beginInterval(name)
        defer { signposter.endInterval(name, state) }
        return try work()
    }

    /// Measures `work` as one interval, on the caller's actor.
    @inlinable
    public static func interval<T, E: Error>(
        _ name: StaticString, isolation: isolated (any Actor)? = #isolation, _ work: () async throws(E) -> T
    ) async throws(E) -> T {
        let state = signposter.beginInterval(name)
        defer { signposter.endInterval(name, state) }
        return try await work()
    }

    /// For an interval that does not fit one closure. End it with `end`.
    public static func begin(_ name: StaticString) -> OSSignpostIntervalState { signposter.beginInterval(name) }

    public static func end(_ name: StaticString, _ state: OSSignpostIntervalState) { signposter.endInterval(name, state) }
}
