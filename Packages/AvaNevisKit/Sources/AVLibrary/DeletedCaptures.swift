import AVCore
import Foundation

/// The captures whose recording the user deleted, to Recently Deleted or for good,
/// while the capture folder was still there: `.deleted-captures.json` in the recordings folder, a list of
/// session IDs, oldest first.
///
/// Usually the recorder removes the folder right after the save, and then nothing
/// is noted: without its folder a capture cannot come back. Only a clean-up that
/// failed leaves one behind.
///
/// An entry goes when its capture folder is gone, so the list is never longer than
/// the number of leftover captures. `limit` only guards against a file that grows
/// for a reason nobody thought of: a capture is about 6 MB a minute, so a device
/// runs out of room long before it holds a thousand of them.
extension FileRecordingLibrary {
    static let deletedCapturesName = ".deleted-captures.json"
    static let deletedCapturesLimit = 1_000

    /// Throws when the list is there and cannot be read for a reason that passes. A
    /// list that stays unreadable is set aside and counts as empty: offering a deleted
    /// recording again is bad, keeping an unsaved one from the user is worse.
    func deletedCaptures() throws -> [String] {
        guard folder.exists(Self.deletedCapturesName) else { return [] }
        do {
            let data = try folder.contents(Self.deletedCapturesName)
            if let sessions = try? JSONDecoder().decode([String].self, from: data) { return sessions }
        } catch where Self.passes(error.code) || !isLibraryReadable() {
            throw error
        } catch {}
        try setDeletedCapturesAside()
        return []
    }

    /// The user deleted the recording of this capture, and the capture is still there.
    /// Recently Deleted is asked too, so that a lost note cannot bring back beside it
    /// what can still be restored.
    func isDeletedCapture(_ session: String) throws -> Bool {
        if try deletedCaptures().contains(session) { return true }
        return captureMayExist(session) && storedEntries().contains { RecordMapping.sessionID($0.row) == session }
    }

    /// The user deleted what was saved from this import, for good or to Recently Deleted. Never
    /// true for a capture, which has the rules above.
    func isDeletedImport(_ source: String) -> Bool {
        CommitIntent.isImport(source)
            && (deletedSources.contains(source) || storedEntries().contains { RecordMapping.commitSource($0.row) == source })
    }

    /// The process or the system is short of something.
    static func passes(_ code: POSIXErrorCode) -> Bool {
        [.EINTR, .EAGAIN, .EBUSY, .EMFILE, .ENFILE, .ENOMEM, .ETIMEDOUT].contains(code)
    }

    /// Before the first unlock no file can be read, and the error is the same as for a
    /// file without permission. The library file has the same protection, so it tells
    /// the two apart. Asked for now: its rows can come from memory.
    func isLibraryReadable() -> Bool {
        guard !folder.isMissing(LibraryFolder.libraryName) else { return true }
        return (try? folder.contents(LibraryFolder.libraryName)) != nil
    }

    private func setDeletedCapturesAside() throws {
        let base = ".deleted-captures.unreadable.\(naming.baseID(for: now()))"
        var name = "\(base).json"
        var counter = 1
        while folder.exists(name) {
            name = "\(base)_\(counter).json"
            counter += 1
        }
        try folder.rename(Self.deletedCapturesName, to: name)
        try folder.sync()
    }

    /// Called before the delete becomes real, so that no crash can come in between.
    func rememberDeletedCapture(_ session: String) throws {
        guard captureMayExist(session) else { return }
        var sessions = try deletedCaptures().filter { $0 != session && captureMayExist($0) }
        sessions.append(session)
        try writeDeletedCaptures(sessions.suffix(Self.deletedCapturesLimit))
    }

    /// The delete did not happen.
    func forgetDeletedCapture(_ session: String) {
        guard let sessions = try? deletedCaptures(), sessions.contains(session) else { return }
        try? writeDeletedCaptures(sessions.filter { $0 != session })
    }

    /// Drops the entries whose capture is gone, and those of a delete that was cut
    /// off before it became real.
    func pruneDeletedCaptures(_ rows: [JSONObject]) throws {
        let sessions = try deletedCaptures()
        let listed = Set(rows.compactMap(RecordMapping.sessionID))
        let kept = sessions.filter { captureMayExist($0) && !listed.contains($0) }
        if kept != sessions { try writeDeletedCaptures(kept) }
    }

    private func writeDeletedCaptures<Sessions: Collection<String>>(_ sessions: Sessions) throws {
        if sessions.isEmpty {
            try folder.remove(Self.deletedCapturesName)
            try folder.sync()
        } else {
            try folder.write(JSONEncoder().encode(Array(sessions)), to: Self.deletedCapturesName)
        }
    }

    /// False only when the folder is certainly not there. A session ID is the name of a
    /// folder; any other text could lead out of the captures folder and names no capture.
    private func captureMayExist(_ session: String) -> Bool {
        guard DesktopNaming.fileName(inPath: session) == session else { return false }
        var info = stat()
        let url = directories.captures.appendingPathComponent("\(session).capture")
        return lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
    }
}
