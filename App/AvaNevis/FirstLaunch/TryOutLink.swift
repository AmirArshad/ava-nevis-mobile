import AVCore
import Foundation

/// Ties the recording of the try-out page to the setup, however it was stopped: on the page, on
/// the lock's cover, by the system, or recovered in a later launch.
@MainActor
struct TryOutLink {
    let preferences: AppPreferences
    let library: any RecordingLibrary
    let directories: AppDirectories

    static var title: String { String(localized: "Try-out") }

    /// The page has started this recording.
    func started(_ session: CaptureSessionID) { preferences.tryOutSession = session.rawValue }

    /// Until the task is cancelled.
    func follow() async {
        // The first value says to look now.
        var isSettled = false
        for await change in await library.changes() where !isSettled || concerns(change) {
            isSettled = await settle()
        }
    }

    /// Whether a change can have to do with the try-out. Nearly all of them come long after it,
    /// and each look reads the library.
    func concerns(_ change: LibraryChange) -> Bool {
        // Not in the library yet: any change can be the one that brings it.
        if preferences.tryOutSession != nil { return true }
        guard let id = preferences.tryOutRecording else { return false }
        return change == .deleted(id) || change == .reloaded
    }

    /// Gives a try-out its name once it is in the library, and forgets one that was deleted.
    ///
    /// - Returns: false when the library could not be read, so that it has to be asked again.
    @discardableResult
    func settle() async -> Bool {
        do {
            if let session = preferences.tryOutSession {
                // Asked first: the recorder removes the folder only once the recording is listed.
                let folder = directories.captures.appendingPathComponent("\(session).capture").path
                let mayStillBeSaved = FileManager.default.fileExists(atPath: folder)
                let saved = try await library.recording(savedFrom: CaptureSessionID(rawValue: session))
                // Another window can have done it, or a new try-out begun.
                guard preferences.tryOutSession == session else { return true }
                if let saved {
                    preferences.tryOutSession = nil
                    preferences.tryOutRecording = saved.id
                    // Without it the recording has its usual name.
                    try? await library.rename(saved.id, to: Self.title)
                } else if !mayStillBeSaved {
                    preferences.tryOutSession = nil
                }
            }
            if let id = preferences.tryOutRecording, try await library.recording(id) == nil, preferences.tryOutRecording == id {
                preferences.tryOutRecording = nil
            }
            return true
        } catch {
            // The library cannot be read now. The next change asks again.
            return false
        }
    }
}
