import AVCore
import Foundation

/// The captures whose recording the user deleted while the capture folder was
/// still there: `.deleted-captures.json` in the recordings folder, a list of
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

    /// Throws when the list is there and cannot be read now. A list with damaged
    /// content counts as empty: offering a deleted recording again is bad, keeping an
    /// unsaved one from the user is worse.
    func deletedCaptures() throws -> [String] {
        guard folder.exists(Self.deletedCapturesName) else { return [] }
        let data = try Data(contentsOf: folder[Self.deletedCapturesName])
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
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

    /// False only when the folder is certainly not there.
    private func captureMayExist(_ session: String) -> Bool {
        var info = stat()
        let url = directories.captures.appendingPathComponent("\(session).capture")
        return lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
    }
}
